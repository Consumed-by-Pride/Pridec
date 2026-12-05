# tests/modules — runtime module-pipeline suite

Each case directory is one whole program: every `.pie` in it is compiled on
a single pfrontc command line (main.pie LAST — the emitted `.c` is named
after the last input), built with the same crt gcc uses for tests/exec
verification, run, and stdout must equal the case's `EXPECT`.

Cases:
- `basic/`  dotted calls into another module, including a zero-argument
  one. Regression test for the module-qualified-call fix (the resolver
  must set recv.resolved to the N_MODULE node; before it, every dotted
  call died as "wrong number of arguments" in the lowerer).
- `types/`  a struct type DEFINED in another module: construction,
  by-value argument, field access through the qualified type name.
- `nested/` a dotted module path (`mod geom.util`, `use geom.util`).
- `stdlib/` a stdlib module used with dotted calls (bits.gcd/popcount/
  isqrt) — the stdlib compiles as a plain multi-file module graph here,
  no special casing.

`tests/pfront/63_modsys` proves mod/use RESOLVES (front-end check); this
suite proves the resolved calls EXECUTE. Run via `bash tests/modules/run.sh`
or `make test-modules`.
