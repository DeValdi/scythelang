# scythelang
A programming language with nice syntax that transpiles to ISO-C, focussing on embedded development.

## Building
Call `zig build test --summary all`. This will also run the tests used by GitHub Actions, currently only encompassing the parser.

## Usage
Run `zig-out/bin/scc.exe` with `stdin` and `stdout` redirected to your source and destination file, respectively.

The batch files file under `testing` are examples of how this works on Windows.

## Documentation

`syntax.ebnf` contains the syntax of the language in EBNF format, as used by the parser.

`semantics.md` describes the formal translation semantics of the synthesizer.