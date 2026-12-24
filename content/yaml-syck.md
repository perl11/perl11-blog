+++
date = "2026-12-24"
title = "syck 0.70: YAML 1.2, the yaml-test-suite, and benchmarks against libyaml"
tags = [ "yaml", "syck", "perl5" ]
+++

# Introduction

[syck](https://github.com/rurban/syck) is the YAML library of why the
lucky stiff, from 2003. It was written to make YAML simple for
scripting languages: a re2c lexer, a bison grammar, and a handler
which gets every node and turns it into a native value. Ruby shipped
it since 1.8, until psych, the libyaml binding, replaced it. Perl kept
it as [YAML::Syck](https://metacpan.org/pod/YAML::Syck), with its own
copy of the library and its own fixes, php as the syck extension.

And there it stayed. The last entry in the ChangeLog was 0.60 from
September 2005. YAML went on to 1.1 and to 1.2, syck stayed at YAML
1.0, with `!!str` parsed as a private tag, leaks, use-after-frees, and
extensions which did not build anymore.

I took the indeyets fork from github, which collected the extensions,
merged the node code of the perl copy, fixed the library and the
extensions, and brought it to YAML 1.2.
[syck 0.70](https://github.com/rurban/syck/releases/tag/0.70)
is out, and a few hours later
[0.71](https://github.com/rurban/syck/releases/tag/0.71), with two
more fixes, see below. Take that. It passes the full
[yaml-test-suite](https://github.com/yaml/yaml-test-suite), which
libyaml does not. And because everybody says that syck is so much
faster than libyaml and nobody has numbers, there are numbers below.
They are not what the README says.

# Fixes

The memory first. All known leaks are gone, which needed an API bump
to `libsyck.so.1`. The use-after-free when cleaning up duplicate
aliases to a single node is fixed. It is 64-bit clean. The CI has an
AddressSanitizer job, and there
is a `make fuzz` target with AFL++ now. The fuzzer found a
heap-buffer-overflow with an empty `!!` tag, and a read before the
buffer after a comment in a `%YAML` directive.

YAML::Syck on CPAN got four CVE's fixed in its copy of libsyck this
summer, with [1.47](https://metacpan.org/release/TODDR/YAML-Syck-1.47/changes).
I ran their tests against this library. Three do not apply: the anchor
tables and the block scalar lexer are different code here, and their
tests passed. One did apply, see below.

Then the parser:

* Tagged or anchored block collections in a sequence entry, which are
  indented less than their tag or anchor.
  ([#11](https://github.com/rurban/syck/issues/11))
* The five BOM's. UTF-16 and UTF-32 documents are read as UTF-8, a
  BOM inside a document is a syntax error.
  ([#13](https://github.com/rurban/syck/issues/13))
* The emitter quotes scalars which look like document markers, as
  `...`.

And the extensions: the ruby extension did not build with gcc 14, and
crashed when the GC marked a node before it was initialized. lua had a
use-after-free in `load`, and `dump` was broken with Lua 5.4. The php
extension could not be loaded, because the symbol table functions were
not exported anymore. The perl `Makefile.PL` appended the library
sources again with every run.

# YAML 1.2

YAML 1.2 is the default now
([#12](https://github.com/rurban/syck/issues/12)), with the implicit
types of its core schema: only `true` and `false` are bools, octals
need the `0o` prefix, no base 60, no commas in numbers, no timestamps,
no merge keys. With the python extension:

```python
>>> syck.load("[yes, no, on, 017, 0o17, 0x1F, 1:30, true, ~]")
['yes', 'no', 'on', 17, 15, 31, '1:30', True, None]
>>> syck.load("[yes, no, on, 017, 0o17, 0x1F, 1:30, true, ~]", version=(1,1))
[True, False, True, 15, '0o17', 31, 90, True, None]
>>> syck.load("%YAML 1.1\n--- [yes, 017]")
[True, 15]
```

A `%YAML 1.1` or `%YAML 1.0` directive selects the old types for its
document, `syck_parser_set_default_version()` and
`syck_emitter_set_default_version()` for all documents without one.

The rest of 1.2 is syntax, and it was most of the work:

* JSON is YAML. No space is needed after a comma, nor before the value
  of a quoted key, and a trailing comma is allowed:
  `{"a":1,"b":[true,null],}`
* `%TAG` directives and tag handles. Since YAML 1.1 `!!str` is the
  shorthand for `tag:yaml.org,2002:str`, and `!name` is a private tag.
  The emitter writes `!!name`, `!name` or `!<uri>`.
* Flow scalars: line folding in plain and quoted scalars, and all the
  escapes, `"\u263A"`.
* The block scalar lexer is new: indentation indicators, leading and
  trailing empty lines, tabs in the content.
* Explicit keys without values, values without keys, empty keys,
  single pairs and explicit keys in flow sequences:

```python
>>> syck.load("? a\n? b\n: c\n")
{'a': None, 'b': 'c'}
>>> syck.load("- [a: 1, ? b]\n")
[[{'a': 1}, {'b': None}]]
```

* What is invalid since YAML 1.1 or 1.2 is a syntax error with these
  versions now: tabs as indentation, multiline implicit keys, block
  collections on the line of a key, bad directives, and more. YAML 1.0
  documents are parsed as before.

There is also a new emitter mode, `syck_emitter_preserve_style()`. It
keeps the scalar and collection styles, the anchors, aliases, tags and
document markers of the parsed nodes. A config file comes out as it
went in. It is opt-in, the default output did not change, and the
extensions do not use it yet.

# The yaml-test-suite

The [yaml-test-suite](https://github.com/yaml/yaml-test-suite) is the
test suite of the YAML spec: 402 tests and subtests in the data
release which is in the tree. 308 are valid and must parse, 94 are
invalid and must fail.

syck 0.70 parses all the valid ones and rejects all the invalid ones.
It also emits what it parsed, with the new emitter mode, and compares
it with the expected `out.yaml`. For 9 tests the nodes are compared
instead of the text, because their `out.yaml` contradicts the
`out.yaml` of other tests with the very same events.

The event streams are not there yet. The test driver prints the
events of the suite, but for 73 tests they do not match the expected
`test.event`. Most of them are the invalid tests, where the events
before the error differ. This is not asserted yet.

For comparison, libyaml 0.2.5 on the same 402 tests, through the
`CLoader` of PyYAML: it rejects 51 of the valid tests and accepts 16
of the invalid ones.

# Extensions

All extensions build again, and all but cocoa and io are tested in a
github actions CI.

| extension | API | status |
|---|---|---|
| perl | `YAML::Syck`, `JSON::Syck` | the code of YAML::Syck 1.36 on the new library, 33 test files |
| ruby | `Syck.load`, `Syck.dump` | the syck gem, which was once in ruby core, tested with ruby 4.0 |
| python | `syck.load`, `syck.load_documents`, `syck.dump` | new, for Python 3 ([#4](https://github.com/rurban/syck/issues/4)) |
| php | `syck_load`, `syck_dump` | tested with php 8.5 |
| lua | `yaml.load`, `yaml.dump` | tested with Lua 5.4 |
| yamlbyte | YAML bytecode | tested |
| cocoa | | in the CI, but github gave me no macOS runner for the last runs |
| io | | untested |

The ruby, perl, php, lua, cocoa and io extensions keep the YAML 1.0
types. Nobody who uses them now should get other data with 0.70. With
perl:

```perl
use YAML::Syck;
use Data::Dumper;
$Data::Dumper::Terse = 1; $Data::Dumper::Indent = 0;

print Dumper(Load("[yes, 017, true, ~, 1.5]"));
# ['yes','017','true',undef,'1.5']
$YAML::Syck::ImplicitTyping = 1;
print Dumper(Load("[yes, 017, true, ~, 1.5]"));
# [!!1,15,!!1,undef,'1.5']
```

The python extension is new, and has YAML 1.2 as default.

A note for the perl people: this is not the YAML::Syck from CPAN.
CPAN has 1.47 from Todd Rinaldo, with its own libsyck 0.61. `ext/perl`
here is the 1.36 code with the 0.70 library below it. Both are
measured below.

# Benchmarks

"syck is much faster than libyaml" is the folklore, and the reason why
perl and php kept it. It is even in the README. I never saw a number.

So there is a `bench/` directory now. A C program parses, loads and
roundtrips with libsyck and with libyaml, and four scripts load and
dump with the syck extension and with the libyaml binding of python,
ruby, php and perl.

The files are five generated ones: block style records, the same as
flow style (JSON with spaces), long scalars in all five styles,
anchors and aliases, and a small config file of 650 bytes for the
overhead per call. And four real ones: the swagger file of the docker
API, a kubernetes CRD of the prometheus operator, the `default.yml` of
rubocop, and the japanese locale of rails-i18n. They are from 5 KB to
750 KB.

Before the timing the C program loads every file with both libraries
and compares a hash over all nodes, and it loads the emitted documents
again. All nine files give the very same nodes with both libraries.
The scripts compare the loaded data of both modules: the same, but for
the rubocop file with its `!ruby/regexp` tags, which PyYAML refuses to
load.

Measured is the best of five runs on one core of a Ryzen 3 3200U.
libsyck is compiled with the `%optflags` of Fedora, as the libyaml of
the system. The numbers are the throughput of syck divided by the
throughput of libyaml, as geometric mean over the files. Over 1 syck
is faster. Differences below 5% are noise.

| | against | | syck / libyaml | range over the files |
|---|---|---|---|---|
| C | libyaml 0.2.5 | parse, no types | **1.16** | 0.92 - 1.71 |
| C | | parse, with types | 1.02 | 0.78 - 1.59 |
| C | | load into a tree | 0.92 | 0.75 - 1.37 |
| C | | load and emit | 0.73 | 0.57 - 1.15 |
| python 3.15 | PyYAML 6.0.3, `CSafeLoader` | load | **7.32** | 5.97 - 9.20 |
| python 3.15 | PyYAML 6.0.3, `CSafeDumper` | dump | **8.31** | 6.40 - 10.55 |
| ruby 4.0 | psych 5.3.1, `unsafe_load` | load | **2.69** | 2.35 - 3.10 |
| ruby 4.0 | psych 5.3.1 | dump | 0.49 | 0.44 - 0.56 |
| php 8.5 | yaml 2.3.0 | load | 1.03 | 0.88 - 1.39 |
| php 8.5 | yaml 2.3.0 | dump | 0.95 | 0.75 - 1.06 |
| perl 5.44 | YAML::XS 0.910 | load | 0.67 | 0.60 - 0.85 |
| perl 5.44 | YAML::XS 0.910 | dump | 1.05 | 0.76 - 1.28 |

So much for the folklore.

In C the lexer is as fast as the one of libyaml or faster, with long
scalars much faster: 131 MB/s against 77 MB/s for the file with the
strings. libyaml does not resolve any types, so the fair comparison is
without them. With the implicit typing of syck, which is one more
re2c lexer over every plain scalar, it is a tie. But syck gives every
node to a handler, which stores it in a symbol table, and the parent
looks its kids up there again by id. Building a tree this way is
slower than `yaml_parser_load`. And the emitter alone, the roundtrip
minus the load, runs at 0.63 of the speed of the libyaml emitter.

With python it is 6 to 10 times faster, in both directions. With ruby
loading is 2.4 to 3.1 times faster, but dumping takes twice as long as
with psych, on every single file. With php there is no difference,
but for the long scalars, which syck loads faster and dumps slower.
Three bindings of the very same two libraries, and three different
answers. These numbers measure the bindings, not the libraries. I have
not profiled them yet.

And perl, which did keep syck for its speed:

| MB/s | load: Syck 1.47 | Syck 0.70 | XS | dump: Syck 1.47 | Syck 0.70 | XS |
|---|---|---|---|---|---|---|
| anchors.yaml | 8.7 | 7.6 | 12.6 | 8.0 | 7.4 | 9.8 |
| config.yaml | 12.2 | 10.6 | 17.6 | 16.1 | 14.3 | 15.2 |
| docker-api.yaml | 16.3 | 15.0 | 22.4 | 20.1 | 18.7 | 14.9 |
| flow.yaml | 8.2 | 7.2 | 11.5 | 9.0 | 8.2 | 8.1 |
| i18n-ja.yml | 17.6 | 15.1 | 22.2 | 23.4 | 21.8 | 20.5 |
| k8s-crd.yaml | 29.1 | 30.3 | 40.9 | 37.5 | 35.1 | 30.8 |
| records.yaml | 6.9 | 6.2 | 9.7 | 8.5 | 7.6 | 7.1 |
| rubocop.yml | 17.8 | 15.9 | 24.1 | 23.3 | 21.3 | 16.6 |
| strings.yaml | 40.7 | 37.7 | 44.6 | 38.4 | 36.2 | 35.2 |

"Syck 1.47" is YAML::Syck from CPAN, "Syck 0.70" is `ext/perl` with
the new library, "XS" is YAML::XS with libyaml. Both YAML::Syck ran
with `$ImplicitTyping` and `$ImplicitUnicode`, because YAML::XS
resolves the booleans and decodes UTF-8, and then all three load the
same data.

YAML::XS loads faster than YAML::Syck. The CPAN version loads at 0.73
of the speed of YAML::XS, the new one at 0.67. Dumping is about the
same, 1.11 and 1.05, with YAML::Syck a bit faster with the real files.
And the new library is 8 to 9% slower than the old one in perl, in
both directions. I do not know yet where.

# Two bugs in 0.70

The benchmark was not finished when it found the first bug. The file
with the long scalars had 9901 nodes with libyaml, and 452 with syck.
No error.

syck reads its input in chunks of 4096 bytes. When a line of a block
scalar ended exactly at the end of the buffer, the next read did not
move the pointers back to the start of the buffer, the new block
scalar lexer saw the limit before its cursor, and took it for the end
of the stream. The document just ended there. The check in
`syck_move_tokens` was off by one. why had fixed that in 2006 already,
and it came back in my fork a year ago, with a cleanup. The old lexer
never asked at this position. My new one did.

Nothing found it. The biggest of the 402 tests of the yaml-test-suite
has 644 bytes, and none of the 15451 inputs in the queue of AFL has
4096. There is a test now, which moves the end of the buffer over
every byte of all five scalar styles.

The second one is CVE-2026-57075, one of the four CVE's which were
fixed in YAML::Syck 1.47. `syck_base64dec` indexed its decode table
with a signed char. A `!!binary` scalar with bytes over 0x7f did read
before the table, and the garbage ended up in the decoded string:

```perl
$ perl -MYAML::Syck -e 'print Load("--- !!binary \x80\x80\x80\x80")' | xxd
00000000: f3cc 30                                  ..0
```

Three bytes of whatever lies before the table. It should be the empty
string.

Both are fixed with
[#72](https://github.com/rurban/syck/pull/72), and released as
[syck 0.71](https://github.com/rurban/syck/releases/tag/0.71). The
0.70 tarball has both, do not use it.

# What's next

The emitter, and the ruby dumper. The handler and its symbol table,
which make loading slower than it has to be. The perl binding, which
should not be slower than the one from CPAN.

The event streams of the yaml-test-suite. The new emitter mode in the
extensions, so that a perl or python script can change one value in a
config file and keep the rest as it was. The security options of the
perl module in the library: a maximal depth, and a policy for
duplicate keys.

And one library again. I asked the maintainer of the old repo, which
got no commit since 2017, if I may
[take it over](https://github.com/indeyets/syck/issues/23).

The code is at [github.com/rurban/syck](https://github.com/rurban/syck),
the benchmarks in
[bench/](https://github.com/rurban/syck/tree/master/bench).
