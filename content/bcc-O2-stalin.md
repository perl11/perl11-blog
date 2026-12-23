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
compiled to plain C arrays of doubles. It follows the sub calls, for the
types of the arguments and return values, it does not store dead values
anymore, and it calls the subs which only compute numbers directly, as C
functions, also with integers, branches, loops and recursion, cloned for
their argument types. The arrays may grow at run-time, also the ones of a
sub, and a loop over a range is a C loop. nbody got 43x faster than with
the previous B::CC -O2,
and is now 83-90x faster than perl, spectral-norm is 16-17x faster than
perl.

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

`$dt` is a sub argument, `my $dt = $_[0];`. Within one sub nothing is known
about it. See below how the calls are followed.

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

# Following the calls

Stalin's analysis is interprocedural: the type set of a parameter is the
union of the types of this argument at all calls of the procedure, the type
set of a call is the union of the types of all values the procedure returns.
Scheme makes this easy, the callers of a procedure are known. In perl
every sub can be called by its name, from anywhere, at any time.

So B::CC needs the *closed* subs first, the subs whose callers are all
known: only called by their name, `f(...)`, from the functions which may
run. These are the main program, INIT and END blocks, the subs perl calls by
itself (DESTROY, FETCH, ...), and everything called or referenced by them.
A sub is not closed with a `\&f`, `&f;`, `goto &f`, `*f`, a reference taken
in a BEGIN block, overloading in its package, or its name as a string
constant or method name: `sort byname @list`, `$SIG{INT} = 'handler'`,
`$obj->name`. And no sub at all is closed, if any of these functions has a
string eval, a `require`, a `->can`, a dynamic method call, `%main::`, a
`\&$name`, or a symbolic reference without `strict refs`. Two things are
only assumed: no XS function calls a sub by a computed name, and no module
keeps the name of a sub from a BEGIN block.

Then the parameters, where the sub only copies its arguments:

```perl
sub advance { my $dt = $_[0]; ... }     # also my ($a, $b) = @_; and shift
advance(0.01);
my $e = energy();
```

The arguments are aliases of the values of the caller, so a sub which
modifies `@_` or passes it on gets no types. And the other way round: until
now every lexical passed to a sub was `any`, the sub could change it. A
lexical passed to a closed sub which only reads its arguments keeps its
type. The types of the arguments, of the return values and of the elements
of the native arrays are inferred together, over all functions, until no
set changes anymore.

```c
	/* closed sub advance({num}): {num} */
	/* closed sub energy(): {num} */
	/* flow type $dt: {num} => num */
```

# Dead stores

For nbody the types of the calls gained nothing measurable. `$dt` was the
last untyped lexical of `advance`, but one `SvNV` per call does not count.
The profile showed where the time went: for every basic block and at the
end of every sub B::CC wrote all its C variables back to their SVs, a
`sv_setnv` for each op temporary and each typed lexical. Nobody reads them:

* An op temporary is dead at the end of a basic block, if it is not on
  the stack. Since 5.22 the temporaries were not even detected as such,
  their pad name is not `&PL_sv_undef` anymore.
* A lexical typed by `-ftype-infer` is not seen by anybody after the end of
  its sub. Only the returned values are written back.
* And its SV need not be introduced and cleared at the end of its scope,
  `SAVECLEARSV`. It is assigned to before it is read. `my ($dx, $dy, ...);`
  now compiles to nothing for the typed ones.

No SSA conversion was needed for this, the liveness at the end of a basic
block is enough. This made nbody 6-7x faster again. What was then
left in the profile of nbody was the C code of `advance` with 46%, and the
perl sub call around it, `pp_entersub` and `pp_leavesub`, with 26%.

# Direct calls

Stalin calls its procedures as C functions with unboxed arguments. A closed
sub can be called the same way, if it only computes numbers. Then it needs
no perl stack, no `@_`, no sub context and no pad:

```c
static NV direct1_advance(pTHX_ NV a0)
{
	NV d1 = 0, d2 = 0, d3 = 0, d5 = 0, ..., n1 = 0, n2 = 0, ...;
	d1 = a0;
	d5 = native1[0] - native1[1];
	d6 = native2[0] - native2[1];
	d7 = native3[0] - native3[1];
	n1 = d5 * d5;
	n2 = d6 * d6;
	n3 = n1 + n2;
	n4 = d7 * d7;
	n5 = n3 + n4;
	n6 = n5;
	if (n6 < 0.0) { PL_curcop = (COP*)(OP*)&cop_list[140];
	    Perl_croak(aTHX_ "Can't take %s of %" NVgf, "sqrt", n6); }
	d8 = Perl_sqrt(n6);
	n7 = d8 * d8;
	n8 = n7 * d8;
	d9 = d1 / n8;
	d2 = native7[0] * d9;
	d3 = native7[1] * d9;
	n9 = d5 * d3;
	native4[0] = native4[0] - n9;
	...
	n155 = d1 * native6[4];
	native3[4] = native3[4] + n155;
	return native3[4];
}
```

and the loop in main, `advance(0.01) for 1 .. $n`, calls it as

```c
	(void)direct1_advance(aTHX_ (0.01));	/* advance */
```

This is a second, tiny code generator, from the optree to C expressions.
It is only used for a closed sub

* which is called with at least the arguments it reads, all numbers, never
  with a list, and which returns a number,
* whose lexicals all hold numbers, or are declared but not used,
* which computes only with constants, lexicals, arguments, elements of
  native arrays, `+ - * /`, `sqrt`, assignments, and calls of other such
  subs. In its first version without any branch or loop, see below.

All values are computed in the order of perl, into C temporaries, the
lexicals and elements are read when they are used, as their aliases on the
perl stack would be. The line number of the `sqrt` error is kept. And the
caller must write back its lexicals before a call of a sub which may die:
an `eval` which catches the error continues with their SVs.

The sub is still compiled as every other sub too, for a call with other
arguments, e.g. `advance($h{dt})`. The arguments of a direct call are
numeric constants, typed lexicals, elements of native arrays, and
`+ - * /` of them.

All three subs of nbody are direct. gcc inlines `advance` into `pp_main`,
which is 93% of the profile now, the rest is the iterator of the loop.
This made nbody 2x faster again. spectral-norm did not gain yet, none of
its subs was direct: the three multiply subs are called with lists, and
`eval_A` was not found to be closed.

# Integers, branches and loops

spectral-norm spends its time in two nested loops over the matrix, which
call `eval_A` for every element:

```perl
sub eval_A {
    use integer;
    my $sum = $_[0] + $_[1];
    my $div = ($sum**2 + $sum) / 2 + $_[0] + 1;
    no integer;
    1 / $div;
}

sub multiplyAv {
    return map {
        my ($i, $sum) = ($_);
        $sum += eval_A($i, $_) * $_[$_] for 0 .. $#_;
        $sum;
    } 0 .. $#_;
}
```

Three things kept `eval_A` from being a C function.

**It was not closed.** A sub is closed if its refcount is the number of its
known holders. `eval_A` had two more: The compiler saves the BEGIN blocks,
and the BEGIN blocks of `use integer;` and `no integer;` hold a refcount of
their outer sub, as `CvOUTSIDE`. They cannot call it by that, so they are
counted now.

**It computes integers.** The direct subs were all `NV`. Now an argument, a
lexical or a return value with only `int` in its type set is an `IV`, and
the ops of `use integer` are computed as their pp functions do, with
unsigned C arithmetic for the overflow. `**` is not changed by `use
integer`, and `pp_pow` has its own integer branch, which is exact where
`pow()` is not. It is copied to a C helper. Also new are `%`, with the sign
of perl and not of C, `++` and `--`, and the errors of perl with their line:
`Illegal modulus zero`, the integer division by zero, and the range outside
of the integers.

**Its arguments had no type.** `$i` and `$_` were `any`. For `$i` the list
assignment `my ($i, $sum) = ($_);` gets a rule: each lexical has the types
of its value. `$#_` is an `int`. And `$_`? It is a global, every sub and
every destructor may assign to it. But `for (0 .. $n)`, and `map` and `grep`
over a range, set it to a new integer for each iteration. So the reads of
`$_` at the begin of the body are an `int`: up to the first op which may
run other code or assign to `$_`. Ops which only push a value, and the
declarations `my $i = $_;` and `my ($i, $t) = ($_, 0);`, run no other
code. As the `my $x;` rule above this needs a bit of flow, and it is enough
here: both arguments of `eval_A($i, $_)` are read before the first call.
Not with a `redo`, which enters the body again with the `$_` the body left.

```c
/* closed sub eval_A({int}, {int}): {num} */
static NV direct1_eval_A(pTHX_ IV a0, IV a1)
{
	IV i1 = 0, d2 = 0, i2 = 0, i3 = 0, i4 = 0, i5 = 0, i6 = 0, d4 = 0;
	NV n7 = 0;
	i1 = (IV)((UV)a0 + (UV)a1);
	d2 = i1;
	i2 = direct_pow_iv(d2, 2);
	i3 = (IV)((UV)i2 + (UV)d2);
	i4 = (2 == -1 ? (IV)(0 - (UV)i3) : i3 / 2);
	i5 = (IV)((UV)i4 + (UV)a0);
	i6 = (IV)((UV)i5 + (UV)1);
	d4 = i6;
	n7 = ((NV)1) / ((NV)d4);
	return n7;
}
```

`$i` and `$_` are not C variables in `multiplyAv`, but their SVs hold an
integer, so the call reads them without the perl stack:

```c
	ncall1 = direct1_eval_A(aTHX_ SvIV(PL_curpad[1]), SvIV(DEFSV));	/* eval_A */
```

This made spectral-norm 3x faster than with -O1. The loops themselves,
`pp_iter` and `$_[$_]`, are still perl ops.

Stalin's procedures have branches and loops, so the direct subs got them
too, even if spectral-norm does not need them: the comparisons, `!`, `&&`,
`||`, `?:`, `if`, `unless`, `elsif`, `else`, `while`, `until`, `for (;;)`,
`for my $i ($from .. $to)`, `next`, `last` and `return`. They are compiled
from the optree to structured C:

```perl
sub f1 { my $n = $_[0]; my $s = 0.5;
  for (my $i = 0; $i < $n; $i++) {
    next if $i == 3; last if $s > 100.0; $s += $i * 0.5;
  }
  $s }
```

```c
static NV direct5_f1(pTHX_ IV a0)
{
	IV d1 = 0, d3 = 0;
	NV d2 = 0, n4 = 0;
	bool b1 = 0, b2 = 0, b3 = 0;
	d1 = a0;
	d2 = (0.5);
	d3 = 0;
	while (1) {
		b1 = (d3 < d1);
		if (!b1) break;
		b2 = (d3 == 3);
		if (b2) {
			goto next1;
		}
		b3 = (d2 > (100.0));
		if (b3) {
			break;
		}
		n4 = ((NV)d3) * (0.5);
		d2 = d2 + n4;
		next1: ;
		d3 = (IV)((UV)d3 + 1);
	}
	return d2;
}
```

Not direct is a sub with a `do {} while`, a label, a `redo`, or with a
logical op whose value is assigned to later in the same expression, as in
`($c ? $x : $y) + ($x = 3)`: perl adds the new `$x`, the C temporary would
hold the old one.

# Recursion and clones

The first version of this post ended with a list of what Stalin does and
B::CC did not. Most of it is done now.

**Recursive subs.** A direct sub was compiled when all subs it calls were
already direct, so it could never call itself. Now all candidates get their
C prototype first, then their bodies are compiled, and a sub which calls a
sub which failed is removed again, until nothing changes. `gcd` calls
itself, `even` and `odd` call each other:

```perl
sub gcd { use integer; my $a = $_[0]; my $b = $_[1];
          return $a if $b == 0; return gcd($b, $a % $b) }
```

```c
static IV direct8_gcd(pTHX_ IV a0, IV a1)
{
	IV d2 = 0, d3 = 0, i2 = 0, i3 = 0;
	bool b1 = 0;
	d2 = a0;
	d3 = a1;
	b1 = (d3 == 0);
	if (b1) {
		return d2;
	}
	if (d3 == 0) { PL_curcop = (COP*)(OP*)&cop_list[17]; Perl_croak(aTHX_ "Illegal modulus zero"); }
	i2 = (d3 == -1 ? 0 : d2 % d3);
	i3 = direct8_gcd(aTHX_ d3, i2);
	return i3;
}
```

The recursion is on the C stack, but that is not new: B::CC always called
the C function of a sub from the C function of its caller. A small sub
overflows the default stack of 8 MB at about 130000 nested calls, as direct
sub and with the previous version.

**Clones.** Stalin clones a procedure which is called with different types,
so that each clone is inferred with its own types (polyvariance). B::CC had
one type set per argument for all calls of a sub. One `sq("7")` somewhere
made the argument of `sq` a `{int,num,str}`, and no call of `sq` could use a
C function. Now a closed sub has a *variant* for each combination of the C
types `IV` and `NV` of the arguments of its calls with numbers. Each variant
is inferred with the arguments of its own calls only, has its own return
type, and is its own C function. A call with any other argument uses the
sub compiled as before.

```perl
sub fib { my $n = $_[0]; return $n if $n < 2; return fib($n - 1) + fib($n - 2) }
print fib(15), " ", fib("10"), "\n";
```

```c
/* closed sub fib({int,num,str}): {int,num,str} */
/* direct sub fib(IV): direct2_fib_IV() */
/* direct sub fib(NV): direct3_fib_NV() */
static NV direct2_fib_IV(pTHX_ IV a0)
{
	IV d1 = 0;
	NV n2 = 0, n3 = 0, n4 = 0, n5 = 0, n6 = 0;
	bool b1 = 0;
	d1 = a0;
	b1 = (d1 < 2);
	if (b1) {
		return ((NV)d1);
	}
	n2 = ((NV)d1) - ((NV)1);
	n3 = direct3_fib_NV(aTHX_ n2);
	n4 = ((NV)d1) - ((NV)2);
	n5 = direct3_fib_NV(aTHX_ n4);
	n6 = n3 + n5;
	return n6;
}
```

`fib(15)` calls the `IV` variant. `$n - 1` is a `num`, as B::CC computes
`-` in doubles, so this one calls the `NV` variant, which calls itself.
`fib("10")` calls the sub compiled as every other sub, and there
`fib($n - 1)` is again a call of the `NV` variant: after the first call
everything runs in C.

It is a small polyvariance. Stalin splits on all abstract types, here are
only the two C types a direct sub can have.

# Arrays which grow

The native arrays were static: set in a BEGIN block, and only accessed with
constant indices. That is what the hand-unrolled nbody needs, and not much
else. Now a lexical array of the main program may be empty at
compile-time and filled at run-time, by `push`, `@xs = ($x, $y)` and
`@xs = (0) x $n`, and it may be accessed with any index, `$xs[$i]`,
`$xs[$_]`, `$xs[$i + 1]`, by `$#xs` and by its size. Such an array is
allocated and extended at run-time. It is still only native if all values
stored into it, anywhere in the program, are `int` or `num`.

With a variable index the question is the bounds check. Stalin proves
it away where it can, and so does B::CC for the usual loop:

```perl
for my $j (0 .. $#xs) { $sum += $xs[$j] }
```

`$j` is only read in the loop, it starts at a number which is not negative
and ends at `$#xs`, and `@xs` is never assigned to again, so it cannot
shrink. The element is read without a check. And the loop itself is a C
loop now: for a range perl creates a new SV for each integer and aliases
the loop variable to it. A `for my $i ($from .. $to)` whose variable is
only read and not captured is compiled with `$i` as `IV`, in the context
of a `while` loop, for `next`, `last` and `redo` (the labels renamed):

```c
	nix8 = native1_n - 1;
	nend1 = nix8;
	ncur1 = 0;
	PUTBACK; (void)PL_ppaddr[OP_ENTERLOOP](aTHX); SPAGAIN;
  lab_iter:
	if (ncur1 > nend1) goto lab_leaveloop;
	i8_j = ncur1;
	if (ncur1 == IV_MAX) nend1 = IV_MIN; else ncur1++;
	nix9 = i8_j;
	d5_sum = d5_sum + native1[nix9];
	goto lab_iter;
```

Any other index is checked as perl does it. A negative index counts from
the end, a read outside of the array is undef, and a store extends the
array:

```perl
$zs[$i] = $ys[$i] + 1;
```

```c
	nix10 = i4_i;
	if (nix10 < 0) nix10 += native2_n;
	nok10 = nix10 >= 0 && nix10 < native2_n;
	rnv0 = 1;
	lnv0 = (nok10 ? (NV)native2[nix10] : 0.0);	/* add */
	d12_tmp = lnv0 + rnv0;
	nix11 = i4_i;
	if (nix11 < 0) { nix11 += native3_n; if (nix11 < 0) DIE(aTHX_ PL_no_aelem, (int)(nix11 - native3_n)); }
	if (nix11 >= native3_n) native_grow_nv(aTHX_ &native3, &native3_u, &native3_n, &native3_max, nix11 + 1);
	native3_u[nix11] = 0;
	native3[nix11] = (NV)(d12_tmp);
```

`native3_u` is the price of such a store. `$zs[$i] = 1` with `$i` beyond
the end creates the elements between, and in perl they are undef, not 0.
An array with a store which is not proven to be in the array has a map of
its undefined elements, which every load checks. `defined $zs[0]` is still
false then, and `$zs[0] + 1` is 1.

## The arrays of a sub

All this was for the lexical arrays of the main program, which exist once.
`my @flags` in a sub is a new array for each call, with a recursive sub
several of them at the same time, and in a loop body a new one for each
iteration. A static C array cannot do that.

So the array of a sub is local to the C function of the sub. Its elements
are the buffer of an SV, which the declaration creates and registers with
`SAVEFREESV`: it is freed at the end of the scope of the declaration,
exactly where perl clears the lexical, also when the sub dies. The size is
the `SvIVX` of this SV, so that all of its state is in memory and the only
C variable is the pointer to the SV: a `die` which is caught by an `eval`
in the sub comes back by `longjmp`, and C variables changed since the
`setjmp` would be lost. No closure may capture such an array, it may not
be used in a sort block, which B::CC compiles to its own C function, and
`my @a if $x;` is not a declaration which is always run.

A direct sub may have such arrays too, with `push` and the list
assignments. It enters a scope and leaves it with each `return`. The sieve
as a sub is one C function now:

```perl
sub sieve {
  my $n = $_[0];
  my $count = 0;
  my @flags = (1) x ($n + 1);
  for my $i (2 .. $n) {
    next unless $flags[$i];
    for (my $k = $i + $i; $k <= $n; $k += $i) { $flags[$k] = 0 }
    $count++;
  }
  $count;
}
```

```c
#define native1 ((IV*)SvPVX(native1_sv))
#define native1_n SvIVX(native1_sv)
#define native1_u SvPVX(native1_usv)

static IV direct1_sieve(pTHX_ NV a0)
{
	IV d2 = 0, i1 = 0, i2 = 0, i4 = 0, i5 = 0, d7 = 0, i6 = 0, i10 = 0, i11 = 0;
	NV d1 = 0, n3 = 0, n8 = 0, d10 = 0;
	bool b7 = 0, b9 = 0;
	SV *native1_sv = 0, *native1_usv = 0;
	ENTER;
	d1 = a0;
	d2 = 0;
	i1 = 1;
	n3 = d1 + ((NV)1);
	i2 = I_V(n3);
	if (native1_sv) SvIV_set(native1_sv, 0); else native1_sv = cc_native_new(aTHX_ 8 * sizeof(IV));
	if (!native1_usv) native1_usv = cc_native_new(aTHX_ 8);
	native1_n = 0;
	cc_native_grow(aTHX_ native1_sv, native1_usv, i2, sizeof(IV));
	for (i2 = 0; i2 < native1_n; i2++) native1[i2] = i1;
	if (native1_n > 0) Zero(native1_u, native1_n, char);
	if (!(d1 > (NV)IV_MIN && d1 < (NV)(IV_MAX / 2 + 1) * 2.0)) { PL_curcop = (COP*)(OP*)&cop_list[5]; Perl_croak(aTHX_ "Range iterator outside integer range"); }
	i4 = 2;
	i5 = I_V(d1);
	while (i4 <= i5) {
		d7 = i4;
		if (i4 == IV_MAX) i5 = IV_MIN; else i4++;
		i6 = d7;
		if (i6 < 0) i6 += native1_n;
		b7 = (i6 >= 0 && i6 < native1_n);
		if (!((b7 ? native1[i6] : 0) != 0)) {
			continue;
		}
		n8 = ((NV)d7) + ((NV)d7);
		d10 = n8;
		while (1) {
			b9 = (d10 <= d1);
			if (!b9) break;
			i10 = I_V(d10);
			if (i10 < 0) i10 += native1_n;
			if (i10 < 0) { PL_curcop = (COP*)(OP*)&cop_list[7]; Perl_croak(aTHX_ PL_no_aelem, (int)(i10 - native1_n)); }
			if (i10 >= native1_n) cc_native_grow(aTHX_ native1_sv, native1_usv, i10 + 1, sizeof(IV));
			native1_u[i10] = 0;
			native1[i10] = 0;
			d10 = d10 + ((NV)d7);
		}
		d2 = (IV)((UV)d2 + 1);
	}
	i11 = d2;
	LEAVE;
	return i11;
}
```

`$n` is a `num` here, the sub is called with `$ARGV[0] + 0`, so `$k` is a
double too. Neither index is proven to be in `@flags`, `$n` is no `$#flags`,
so both are checked.

## Loops over `$_` and `@_`

The inner loops of spectral-norm were left:

```perl
$sum += eval_A($i, $_) * $_[$_] for 0 .. $#_;
```

`$_` is a global. A sub called in the body, the `FETCH` of a tied
argument, or a reference taken in the body may see it or change it, so
it cannot be only an `IV` as the `$i` of `for my $i (...)`. So the loop
keeps the context of perl, which saves and restores `$_`, and the SV of
`$_`. But the range is in two C variables, and `pp_iter` is inlined: it
sets the integer of the SV, or creates a new SV if anything else holds
the old one, as perl does.

`$_[$_]` was a `pp_multideref`, for which the result of `eval_A` had to
be a new mortal SV on the perl stack. Now it is fetched inline, with all
the cases of perl: a tied `@_`, an index beyond the end or from the end,
`undef` or a reference as index, with their warnings. And the expression
of a `for` statement modifier was split into two basic blocks at the
`+=`, with both operands written to the perl stack in between: the old
basic block analysis took the first kid of every list op as a jump
target. The loop is now:

```c
	PUTBACK; PL_op = Perl_pp_enteriter(aTHX); SPAGAIN;
	cx = &cxstack[cxstack_ix];
	ncur1 = cx->blk_loop.state_u.lazyiv.cur;
	nend1 = cx->blk_loop.state_u.lazyiv.end;
  lab_iter:
	if (ncur1 > nend1) goto lab_leaveloop;
	cc_iter_defsv(aTHX_ ncur1);
	if (ncur1 == IV_MAX) nend1 = IV_MIN; else ncur1++;
	ncall1 = direct1_eval_A(aTHX_ SvIV(PL_curpad[1]), SvIV(DEFSV));	/* eval_A */
	PL_op = (OP*)&unopaux_list[0];
	argelem1 = cc_args_elem(aTHX_ cc_args_index(aTHX_ GvSVn(PL_defgv)));
	rnv0 = SvNV(argelem1);
	lnv0 = ncall1;	/* multiply */
	d4_tmp = lnv0 * rnv0;
	d2_sum = SvNV(PL_curpad[2]);
	d2_sum = d2_sum + d4_tmp;
	sv_setnv_mg(PL_curpad[2], d2_sum);
	PP_UNSTACK;
	goto lab_iter;
  lab_leaveloop:
	PL_op = (OP*)&binop_list[8];
	PUTBACK; PL_op = Perl_pp_leaveloop(aTHX); SPAGAIN;
```

`$sum` is still an SV: it is `undef` before the loop, and returned as
`undef` by the `map` without arguments. This made spectral-norm 3x
faster, from 0.78 and 0.81 to 0.26 and 0.27 seconds.

# Benchmarks

nbody 500000 and spectral-norm 1200, user CPU seconds, on non-threaded
cperl 5.32.0 and perl 5.44.0, both built with LTO, compiled with
`cc_harness` (gcc -O2), the best of 5 runs at a load average below 2.
Both are in B::C as
`t/nbody.pl` and `t/spectralnorm.pl`, and are tested by `t/cc_bench.t`.
"CC before" is -O2 of the previous version, with `-ftype-infer` for the
lexicals, but without the native arrays, the inlined `$lex[const]` and
`sqrt`, and the bug fixes below. The other columns are the new version.

| | perl | CC before | CC -O1 | CC -O2,-fno-type-infer | CC -O2 |
|---|---|---|---|---|---|
| cperl5.32.0 nbody | 3.70 | panic | 1.07 | 1.08 | **0.041** |
| cperl5.32.0 spectral-norm | 4.52 | panic | 2.57 | 2.65 | **0.26** |
| perl5.44.0 nbody | 3.50 | 1.81 | 1.55 | 1.53 | **0.042** |
| perl5.44.0 spectral-norm | 4.40 | panic | 2.48 | 2.54 | **0.27** |

nbody with -O2 is 90x faster than interpreted cperl and 83x faster than
interpreted perl 5.44, and 43x faster than the previous B::CC -O2. All of
it needs `-ftype-infer`: -O2 is 26x (cperl) and 36x (perl5) faster than
`-O2,-fno-type-infer`. With the native arrays alone, the first version of
this post, it was 0.49 and 0.56 seconds, without the dead stores 0.084 and
0.082, and with the direct calls it is 0.04. At 40 ms the timer is not
exact anymore, ten runs in a row were between 0.039 and 0.062.

spectral-norm with -O2 is 17x faster than interpreted cperl, 16x faster
than interpreted perl 5.44 and 9.2-9.9x faster than -O1 or
`-O2,-fno-type-infer`. Before the direct call of `eval_A` -O2 needed 2.34
and 2.09 seconds, with the former builds of both perls, with it 0.78 and
0.81, and with the loops over `$_` and `@_` 0.26 and 0.27.

Recursion, clones, growing arrays and C loops over a lexical changed
little for these two: nbody is unrolled by hand to constant indices, for
exactly the reason that `$a[$i]` was slow, and spectral-norm keeps its
numbers in `@_`. So two
small programs for the new parts, a recursive `fib` and a sieve, in the
main program and as the sub above, called as `sieve($n)` with
`my $n = $ARGV[0] + 0;`, with `fib 32` and `sieve 3000000`:

```perl
sub fib { my $n = $_[0]; return $n if $n < 2; return fib($n - 1) + fib($n - 2) }
print fib(@ARGV ? $ARGV[0] : 20), "\n";
```

```perl
my $n = @ARGV ? $ARGV[0] + 0 : 1000;
my $count = 0;
my @flags = (1) x ($n + 1);
for my $i (2 .. $n) {
  next unless $flags[$i];
  for (my $k = $i + $i; $k <= $n; $k += $i) { $flags[$k] = 0 }
  $count++;
}
print "$count\n";
```

| | perl | CC -O2 previous | CC -O2 |
|---|---|---|---|
| cperl5.32.0 fib | 1.24 | 1.07 | **0.005** |
| cperl5.32.0 sieve | 1.61 | 1.17 | **0.19** |
| cperl5.32.0 sieve as sub | 1.34 | 1.11 | **0.096** |
| perl5.44.0 fib | 1.26 | 0.89 | **0.005** |
| perl5.44.0 sieve | 1.46 | 1.13 | **0.19** |
| perl5.44.0 sieve as sub | 1.47 | 1.16 | **0.11** |

The 0.005 seconds of `fib 32` are mostly the start of the program.
`fib 40`, with 331 million calls, takes about 0.28 seconds. The sieve in
the main program is 7.6-8.5x faster than perl, as a sub, the C function
above, 13-14x. In the main program its inner loop is the C-style `for`,
with `@flags` as `IV` array, and one `PP_UNSTACK` per iteration is all
that is left of perl (the labels renamed):

```c
  lab_cond:
	rnv0 = d1_n; lnv0 = d12_k;	/* le */
	b0 = lnv0 <= rnv0;
	if (!b0) { PUSHs((SV*)(b0 ? &PL_sv_yes : &PL_sv_no)); goto lab_leaveloop;}
	i12_k = d12_k;
	nix6 = i12_k;
	if (nix6 < 0) { nix6 += native1_n; if (nix6 < 0) DIE(aTHX_ PL_no_aelem, (int)(nix6 - native1_n)); }
	if (nix6 >= native1_n) native_grow_iv(aTHX_ &native1, &native1_u, &native1_n, &native1_max, nix6 + 1);
	native1_u[nix6] = 0;
	native1[nix6] = (IV)(0);
	d12_k = d12_k + i9_i;
	PP_UNSTACK;
	goto lab_cond;
```

In the first runs interpreted cperl 5.32 was 30% slower than perl 5.44 on
nbody, 4.82 to 3.66 seconds. With the overflow builtins of the compiler it
skipped the fast path of `pp_add` and `pp_multiply` for two NVs, and
converted them to integers and back. This is fixed in cperl now, both are
within 5%. Compiled with -O1, cperl is faster on nbody. With -O2 there is
no perl left in the inner loop, and both are the same.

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

The direct calls had a bug of their own, which neither benchmark showed.
`my $i = 3; print sq($i);` printed 0: the 3 was still in the C variable of
the untyped `$i`, and the call read the SV. The test for the clones found
it.

And a sieve found the next one, in the new code. After a `?:` B::CC compiles
the ops which follow once for each branch, up to the next jump target. A
C loop after `my $n = @ARGV ? shift : 1000;` was declared twice, and an
element could be stored with the index variable of the other copy. The C
variables of an op which are used across basic blocks have one fixed name
per op now.

# What's next

Stalin still goes further. Its analysis is over all types, B::CC only knows
numbers: no strings, no hashes, no arrays of arrays. The arguments of
spectral-norm are still SVs in `@_`, and its `map` returns a list of
SVs. The lexical arrays of a closure are
not native, and an array filled by `map` or from a list of unknown length
is not either. And the types are still
one set per lexical for the whole sub: with an SSA form a lexical which is
first a string and then a number would be two variables with two types.

The code is in the [flow-analysis
branch](https://github.com/rurban/perl-compiler/tree/flow-analysis) of B::C,
see `perldoc B::CC`, sections `flow_analysis`, `native_analysis`,
`ipo_analysis` and `direct_analysis`, and the
Stalin docs in
[stalin/doc](https://codeberg.org/Bunny351/stalin/src/branch/master/doc),
esp. [03-flow-analysis.md](https://codeberg.org/Bunny351/stalin/src/branch/master/doc/03-flow-analysis.md).
