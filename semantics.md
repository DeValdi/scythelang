# Scythe → C: translation semantics

Derived from `src/synthesis/Synthesizer.zig` and `syntax.ebnf` (commit `8af20b4`).
Every example below is real output of `scc` built from that commit; the generated C
was also fed to `gcc 13 -std=c2x` to see which rules actually produce valid C
(deviations are collected in §10).

**Idea.** Scythe has no type system of its own. The meaning of a program is the meaning
of the C program it is translated to: `⟦P⟧ = C`. Type checking, overload/conversion
rules and undefined behaviour are inherited from C23. What *is* defined here is
(a) the translation, (b) the small amount of static analysis it needs (scopes, first
assignment, coroutine state layout), and (c) the coroutine semantics it implements.

**Rule IDs** (for cherry-picking): `N-` names, `T-` types, `E-` expressions, `Y-` contextual typing,
`D-` declarations, `S-` statements, `C-` coroutines, `P-` program.

**Good candidates for slides**: `S-Assign` (declaration vs. assignment), `S-If` (the
double scope), `S-Break` (indexed scope jumps), `C-State` + `C-Yield` (coroutines as a
state-struct + `switch`), `D-Generic` (templates as macros), `E-Prec` (printing without
parentheses is safe), `P-Order` (declarations hoisted, so no forward declarations).

---

## 0. Notation

| Symbol | Meaning |
|---|---|
| `⟦X⟧ᵀ ⟦X⟧ᴱ ⟦X⟧ˢ ⟦X⟧ᴰ` | translation of a type / expression / statement / top-level item |
| `"text"` | literal C text; `·` concatenation; `⟦X⟧*` a list translated element-wise and separated as in C |
| `Σ` | global state: `exp` exported names, `mem` struct/union members by type name, `inst` instantiations already emitted, `λ` lambda counter, `usesCo` |
| `φ = ⟨macro, co, loop⟩` | function context: generic (emitted as a macro)? coroutine? directly inside a loop body? |
| `𝒱` | scope tree of one function: each node holds an ordered map `Name ↦ type` and an ordered list of child nodes (built by `collect`, §7.1) |
| `π = [i₁,…,i_k]` | path of the current scope in `𝒱` (sibling indices); `[]` is the function scope; `π↾m` is its first `m` elements |
| `seen(Γ)` | names already introduced along the current scope chain; `Γ[x]` adds `x` |
| `L_c(π)`, `L_b(π)` | the C labels `continue__scope__i₁__i₂…` and `break__scope__i₁__i₂…` (`continue__scope` / `break__scope` for `[]`) |
| `Γ ⊢ s ⇝ c ⊣ Γ′` | statement `s` translates to the C text `c`, extending `Γ` to `Γ′` |
| `κ(x)` | variable renaming used inside coroutines (§7.2); the identity otherwise |

Side effects of translating a construct are additions to *sections* of the output (§9);
they are written `⇒ Section: text` (the sections are listed in §8).

---

## 1. Names (`N-`)

Scythe identifiers cannot contain a double underscore (grammar rule `rest`), and `$` is not
used at all (it is not ISO C). Every generated name uses `__` as separator, so generated
names never clash with user names and are valid ISO C identifiers.

| Scythe | C | Rule |
|---|---|---|
| `f<τ₁,…,τₙ>` (function or type use) | `f__⟦τ₁⟧…__⟦τₙ⟧` (`f##__##A##__##B` inside a generic macro body) | N-Inst |
| declaration of generic `f` / `T` | macros `f__decl(A,…)`, `f__defn(A,…)` | N-Macro |
| return type of function `f` | `typedef R RetType__f;` | N-Ret |
| coroutine state of `f` | `State__f` (type) , parameter `co__State` | N-State |
| hoisted local `x` | `var__x` ; child scope `i` | `branch__i` ; resume point | `line` | N-Hoist |
| lambda number `n` | `Lambda__n` | N-Lambda |
| enum literal `E::C`, enum constant `C` of `enum E` | `E__C` | N-Enum |
| `cmacro m(..)` | `m__CMacro(..)` | N-CMacro |
| scope labels | `continue__scope__i₁__i₂…`, `break__scope__i₁__i₂…` | N-Label |

---

## 2. Types (`T-`)

```
⟦char⟧ᵀ=char  ⟦short⟧ᵀ=short  ⟦int⟧ᵀ=int  ⟦long⟧ᵀ=long  ⟦long long⟧ᵀ=long long
⟦unsigned t⟧ᵀ = "unsigned " · ⟦t⟧ᵀ        ⟦float⟧ᵀ=float  ⟦double⟧ᵀ=double
⟦void⟧ᵀ=void   ⟦bool⟧ᵀ=bool                                         (T-Base)

⟦T⟧ᵀ = T                                                              (T-Named)

⟦T<τ⃗>⟧ᵀ = T__⟦τ₁⟧ᵀ…__⟦τₙ⟧ᵀ
     ⇒ TypeDecl: T__decl(⟦τ⃗⟧ᵀ)   ⇒ TypeDefn: T__defn(⟦τ⃗⟧ᵀ)   (once per mangled name, `inst`)   (T-Inst)

⟦*τ⟧ᵀ = typeof(⟦τ⟧ᵀ *)                                                 (T-Ptr)

⟦[e]τ⟧ᵀ = typeof(⟦τ⟧ᵀ[⟦e⟧ᴱ])                                           (T-Array)

⟦*f<τ⃗>⟧ᵀ = State__f__⟦τ⃗⟧ᵀ        -- NOT a C pointer: the state object itself (T-CoState)

⟦fn(a₁:τ₁,…) ρ⟧ᵀ = ⟦ρ⟧ᵀ "(" ⟦τ₁⟧ᵀ a₁ "," … ")"     (ρ defaults to void)  (T-Fn)
```

`T-CoState` is the one non-obvious rule: a variable `s: *gen` becomes a *value* of struct
type `State__gen`; the pointer appears only at the call (`gen(&s, …)`).

---

## 3. Expressions (`E-`)

Let `κ` be the coroutine renaming (§7.2), identity outside coroutines.

```
Literals
⟦n⟧ᴱ  (int literal, suffix class k)
   = prefix · n · "u"? · ("l" | "ll")?          suffix u ⇒ "u"; l ⇒ "l"; ll ⇒ "ll"
   with prefix/closing paren "(char)(" / "(short)(" / "(unsigned char)(" / "(unsigned short)("
   for the c / s suffix classes (no C literal suffix exists for them)          (E-Int)
     5ull ↦ 5ull      3c ↦ (char)(3)      2us ↦ (unsigned short)(2u)
⟦1.5f⟧ᴱ = 1.5f        ⟦1.5d⟧ᴱ = 1.5                                             (E-Float)
⟦true⟧ᴱ=true   ⟦null⟧ᴱ=nullptr   ⟦"s"⟧ᴱ="s"   ⟦'c'⟧ᴱ='c'   (raw text kept)     (E-Atom)
⟦T{m₁=e₁,…}⟧ᴱ   = (⟦T⟧ᵀ){ .m₁ = ⟦e₁⟧ᴱ, … }                                      (E-Struct)
⟦T.m{e}⟧ᴱ       = (⟦T⟧ᵀ){ .m = ⟦e⟧ᴱ }                                           (E-Union)
⟦E::C⟧ᴱ         = E__C                                                             (E-Enum)
⟦{e₁,…,eₙ}⟧ᴱ    = {⟦e₁⟧ᴱ, …, ⟦eₙ⟧ᴱ}                                              (E-Array)
   a *declaration* by an array literal spells the type out, because C23 `auto` cannot deduce
   from a brace list:   x = {e₁,…,eₙ}  ⇝  typeof(⟦ty(e₁)⟧ᵀ[n]) x = {…}   (`auto` if ty(e₁) is unknown)

Names and structure
⟦x⟧ᴱ = κ(x)                          ⟦f<τ⃗>⟧ᴱ = f__⟦τ⃗⟧ᵀ ⇒ FnDecl: f__decl(⟦τ⃗⟧ᵀ)
                                                  ⇒ FnDefn0: f__defn(⟦τ⃗⟧ᵀ)   (once) (E-Ref)
⟦(e)⟧ᴱ = "(" ⟦e⟧ᴱ ")"
⟦op e⟧ᴱ = op' ⟦e⟧ᴱ                   op' = "!" for `not`, otherwise op                 (E-Un)
⟦a op b⟧ᴱ = ⟦a⟧ᴱ " " op' " " ⟦b⟧ᴱ     op' = "&&" for `and`, "||" for `or`, else op   (E-Bin)
⟦e as τ⟧ᴱ = "(" ⟦τ⟧ᵀ ")(" ⟦e⟧ᴱ ")"                                                (E-Cast)
⟦e.m⟧ᴱ = ⟦e⟧ᴱ ".m"     ⟦e[i]⟧ᴱ = ⟦e⟧ᴱ "[" ⟦i⟧ᴱ "]"     ⟦e(a⃗)⟧ᴱ = ⟦e⟧ᴱ "(" ⟦a⃗⟧ᴱ,* ")"
```

`.` never becomes `->`: `p.m` on a pointer is written `(*p).m` in Scythe.

**E-Prec — printing without parentheses is safe.** `E-Un`/`E-Bin` emit no parentheses.
This is sound because the grammar's precedence/associativity table (`expr_0 … expr_12`)
is C's table with `and→&&`, `or→||`, `not→!`, left-associative everywhere, and explicit
parentheses survive as the `(e)` primary. Hence *re-parsing the C text yields the tree the
parser built* (`a & b == c` means `a & (b == c)` in both languages, on purpose).

**E-Lambda — lambda lifting without capture.**
```
⟦fn(sig){body}⟧ᴱ = Lambda__n           (n = Σ.λ, then Σ.λ += 1)
   ⇒ FnDecl:  static ⟦ret⟧ᵀ Lambda__n(⟦sig⟧); typedef ⟦ret⟧ᵀ RetType__Lambda__n;
   ⇒ Lambdas: static ⟦ret⟧ᵀ Lambda__n(⟦sig⟧) { …translation of body as a fresh function… }
```
The body is translated as an independent function, so free variables of the enclosing
function are *not* captured (they become undeclared C identifiers). A lambda value is a C
function name, i.e. a function pointer.

---

## 4. Contextual typing `ty` (`Y-`)

Scythe does not check types. A partial function `ty(e)` guesses the type of an expression
in exactly two places, and **everywhere else the translation relies on C23 `auto`**:

1. the underlying type of an enum (`D-Enum`),
2. the field type of a hoisted coroutine local (`C-State`).

```
ty(int lit)=its int type   ty(float lit)=float/double   ty(true|false)=bool
ty('c')=char   ty("s")=const char *   ty(null)=nullptr_t   ty({e₀,…})=[n]ty(e₀)
ty(T{…})=ty(T.m{…})=T     ty(E::C)=E__C
ty(x) = type recorded for x in 𝒱 (else void = unknown)
ty(a ⊕ b) = double if either is double; else float if either is float;
            both ints ⇒ match(ty a, ty b); both bool ⇒ bool; else void
ty(e as τ)=τ   ty(&e)=*ty(e)   ty(*e)=pointee of ty(e)   ty(~e|+e|-e)=promote(ty e)
ty(e[i]) = element type of ty(e)    ty(e.m) = type of member m of ty(e), via Σ.mem
ty(f(…)) = RetType__f (named callee) | declared return type (lambda)
```
`match` (a simplified "usual arithmetic conversion"): same signedness ⇒ the type of
larger rank (`char<short<int<long<long long`); mixed ⇒ the unsigned operand if its rank ≥
the other's, otherwise the signed one. `void` means *unknown*: if it reaches a coroutine
state field, the generated C is ill-formed.

---

## 5. Declarations (`D-`)

All declarations are hoisted into sections (§8), so Scythe needs no forward declarations.

```
⟦import a.b⟧ᴰ       ⇒ Imports: #include "a.h" ; #include "b.h"     (one per path element) (D-Import)
⟦cmacro m(a⃗) {b}⟧ᴰ  ⇒ CMacros:  #define m__CMacro(a⃗) b
⟦smacro …⟧ᴰ         = ε        (expanded before translation, nothing emitted)           (D-Macro)
⟦export x, …⟧ᴰ      ⇒ Exports: // x      and  Σ.exp ∪= {x, …}                           (D-Export)
```

**Static rule (`D-Static`).** A function, or a global declaration `x: τ`, gets `static`
unless its name is in `Σ.exp`. Externs (functions and variables) are never `static`. (A generic function is never exported, hence always static.
`D-GlobalDefn` below never emits `static`.)

```
⟦struct T {m₁:τ₁,…}⟧ᴰ                                                           (D-Struct)
   ⇒ TypeDecl: typedef struct T T;
   ⇒ TypeDefn: typedef struct T { ⟦τ₁⟧ᵀ m₁; … } T;           and  Σ.mem[T] = [m₁:τ₁,…]
⟦union T {…}⟧ᴰ  = same with `union`                                               (D-Union)

⟦enum E {C₁ = e₁, C₂, …}⟧ᴰ                                                       (D-Enum)
   ⇒ TypeDefn: typedef enum [: U] { E__C₁ = ⟦e₁⟧ᴱ, E__C₂, … } E;      (constants are namespaced)
   U = fold(match, [ty(eᵢ) | eᵢ has an int type]) ; no ": U" if no member has a value

⟦alias A<p⃗> = τ⟧ᴰ = ε           (nothing is emitted)                               (D-Alias)
   every use `A<σ⃗>` of the alias is replaced by τ[p⃗ := σ⃗] (substitution on the type tree)
   before ⟦·⟧ᵀ is applied:   ⟦A<σ⃗>⟧ᵀ = ⟦τ[p⃗ := σ⃗]⟧ᵀ
   (so a generic alias of a generic type instantiates that type, `T-Inst`)

⟦extern fn f(sig)⟧ᴰ ⇒ Externs: extern ⟦ret⟧ᵀ f(⟦sig⟧);  typedef ⟦ret⟧ᵀ RetType__f;    (D-ExternFn)
⟦x: τ⟧ᴰ  (global)   ⇒ GlobalVars: [static] ⟦τ⟧ᵀ x;                                   (D-GlobalDecl)
⟦extern x: τ⟧ᴰ      ⇒ Externs:     extern ⟦τ⟧ᵀ x;
⟦x = e⟧ᴰ (global)   ⇒ GlobalVars: auto x = ⟦e⟧ᴱ;                                      (D-GlobalDefn)
```

**D-Generic — templates are macros.** A struct/union/function with compile-time
parameters `p⃗` is *not* translated eagerly; it becomes a pair of macros, and each distinct
instantiation (`T-Inst`, `E-Ref`) expands them once:

```
⟦struct T<A,B> {…}⟧ᴰ
   ⇒ TypeDeclMacros: #define T__decl(A,B) typedef struct T##__##A##__##B T##__##A##__##B;
   ⇒ TypeDefnMacros: #define T__defn(A,B) typedef struct T##__##A##__##B { … } T##__##A##__##B;   (lines joined by \)
use T<int,double>  ⇒ TypeDecl: T__decl(int,double)   ⇒ TypeDefn: T__defn(int,double)
```
Functions are analogous (`f__decl`, `f__defn`; the expansion lands in *Function
Declarations* / *Function Definitions 0*, which precede the section for ordinary functions).
Instantiation is memoised on the mangled name (`Σ.inst`). In a macro body every `__` is pasted
as a token of its own (`##__##`), so that no macro parameter is glued to the separator.

**D-Fn — function definition.**
```
⟦fn f(sig) ρ { s* }⟧ᴰ
   ⇒ FnDecl:  [static] ⟦ρ⟧ᵀ f(⟦sig⟧);   typedef ⟦ρ⟧ᵀ RetType__f;
   ⇒ FnDefn1: [static] ⟦ρ⟧ᵀ f(⟦sig⟧) {
                 continue__scope:;
                 ⟦s*⟧ˢ                        (with Γ₀ = ⟨π=[], seen = params⟩)
                 break__scope:;
              }
```
Parameters count as already seen, so `a = …` on a parameter assigns instead of redeclaring.
For a coroutine the signature gains a first parameter and the body is wrapped (§7).

---

## 6. Statements (`S-`)

Statements are separated by `;` in C. `⊣ Γ′` only ever adds names to `seen`.

**S-Assign — first assignment is a declaration.**
```
x ∉ seen(Γ)                                       x ∈ seen(Γ)
────────────────────────────────────           ───────────────────────────────
Γ ⊢ x = e ⇝ auto x = ⟦e⟧ᴱ ⊣ Γ[x]                Γ ⊢ x = e ⇝ x = ⟦e⟧ᴱ ⊣ Γ

lv not a bare name ⟹ Γ ⊢ lv = e ⇝ ⟦lv⟧ᴱ = ⟦e⟧ᴱ ⊣ Γ
```
`seen` is scope-aware: an inner scope sees the names of its enclosing scopes, and names
introduced in a scope are forgotten when it ends.

```
Γ ⊢ x: τ ⇝ ⟦τ⟧ᵀ x ⊣ Γ[x]                 Γ ⊢ f(a⃗) ⇝ ⟦f(a⃗)⟧ᴱ ⊣ Γ             (S-Decl, S-Call)
Γ ⊢ return e ⇝ return ⟦e⟧ᴱ               Γ ⊢ return ⇝ return                   (S-Return)
```

**S-Block.** A block is a scope: it gets the path `π·i` (`i` = number of sibling scopes
already closed at this level) and its own jump labels.
```
Γ ⊢ { s* } ⇝ "{" L_c(π·i): ⟦s*⟧ L_b(π·i): "}"      (both labels use the block's own path)
```

**S-If — the double scope.** An `if` statement opens *two* scopes: a wrapper `π·i`, which
holds the optional definition `d`, and the branch body `π·i·0`. The `else`/`elif` part is
`π·i·1`; an `elif` is the nested `if` translation of the remaining chain inside it.
```
Γ ⊢ if [d;] c { S₁ } else-part ⇝
  { L_c(π·i):
    [auto d = ⟦e_d⟧ᴱ;]                  -- `auto` iff d ∉ seen, as in S-Assign
    if (⟦c⟧ᴱ) { L_c(π·i·0): ⟦S₁⟧ˢ L_b(π·i·0): }
    [else { L_c(π·i·1): ⟦else-part⟧ L_b(π·i·1): }]
    L_b(π·i): }

else-part for `elif [d′;] c′ {S′} rest` = the translation of `if [d′;] c′ {S′} rest` at path π·i·1
else-part for `else [d″;] {S″}`          = [auto d″ = ⟦e″⟧ᴱ;] ⟦S″⟧ˢ     (same `auto` rule)
```
So `d` is visible in the condition, in `S₁` and in all later `elif`/`else` branches, and
nowhere after the `if` (the wrapper is a C block).
```
if i == 3 {…} elif j = i*2; j > 8 {…} else k = 1; {…}
↦ { if (i == 3) {…} else { { auto j = i * 2; if (j > 8) {…} else { auto k = 1; … } } } }
```

**S-For.** The header and the body share *one* scope `π·i`; `continue` lands at the end of
the body, `break` after the loop.
```
Γ ⊢ for [d;] c [; u] { S } ⇝
  for ([init]; ⟦c⟧ᴱ; [⟦u⟧ˢ]) { ⟦S⟧ˢ L_c(π·i): }  L_b(π·i):
init = x = ⟦e⟧ᴱ  prefixed by `auto ` iff x ∉ seen            (u is ANY statement)
```
The semicolons exist in the source iff `d` / `u` exist (`for c {…}` is a `while`).

**S-Break / S-Continue — jumps are relative to *scopes*, not to loops.** Let `d` be the
number of open scopes (function scope = 1) and `π` the current path.
```
break                 (in a loop body)  ⇝ break;          continue  ⇝ continue;
break / continue      (otherwise)       ⇝ goto L_b(π);    goto L_c(π);
break n  ⇝ switch (n) {  case  k: goto L_b(π↾(k-1));   case -k: goto L_b(π↾(d-k));  | k = 1…d }
continue n  = the same with L_c
```
`k` counts scopes from the outermost (`1` = function) and `-k` from the innermost (`-1` =
current scope). In `linkedlist.scy`, `break -3` inside an `if` inside a `for` jumps to the
label *after the loop*. An unindexed `break` in a non-loop scope leaves only that scope and
an unindexed `continue` there restarts it (label at the start of the scope).

---

## 7. Coroutines (`C-`)

A function is a **coroutine** iff its body contains a `yield` (searched through blocks,
`if`/`elif`/`else` bodies, `for` bodies and `for` update statements; lambdas are separate).
A coroutine keeps its locals in a *state object* and is resumed by calling it again. The
translation is the classic "`switch` on a saved line number" technique (Duff's device).

### 7.1 `C-Collect` — which locals exist, and where

Before translating a coroutine, a pre-pass builds the scope tree `𝒱` (this is the same tree
whose paths `π` and labels `L(π)` the statement rules use):

| statement | effect on `𝒱` (current node `N`) |
|---|---|
| `x = e` (bare name) | if `x` is not in `N` or an ancestor: add `x ↦ ty(e)` to `N` |
| `x: τ` | add `x ↦ τ` to `N` |
| `{ s* }` | new child of `N`; collect `s*` into it |
| `for d; c; u { S }` | new child `F` of `N`; add the loop variable to `F`; collect `S` into `F` |
| `if d; c {S₁} …` | new child `W` of `N` holding `d`; child 0 of `W` for `S₁`; if there is an `elif`/`else`, child 1 `E` of `W`: for `elif`, collect the nested `if` into `E`; for `else d″; {S″}`, put `d″` in `E` and collect `S″` into `E` |

Parameters are *not* locals of the state (they are passed again on every resume).

### 7.2 `C-State` — the state type and `κ`

```
State__f = struct { int line;  bake(N₀) }

bake(N) = ⟦ var__x : τ ⟧ for each (x ↦ τ) in N          -- the node's own locals
          · [ union { struct { bake(Nᵢ) } branch__i  |  child Nᵢ with bake(Nᵢ) ≠ ε } ]
```
Children keep their *original* sibling index `i` even when empty siblings are omitted. Sibling
scopes are never live at the same time, so they **overlay in a `union`**. (Empty structs and
unions are omitted because ISO C forbids them.)

```
κ(x) = (*co__State) · (.branch__i₁ … .branch__i_m) · .var__x
```
where `i₁…i_m` are the sibling indices from the root to the *first node on the current
path whose locals contain `x`*. If no node declares `x` (parameter, global, function):
`κ(x) = x`. Inside a coroutine `S-Assign` never emits `auto`, and `x: τ` emits only
`/* skipped declaration of x */`: every local already lives in the state.

### 7.3 `C-Sig`, `C-Yield`, `C-Init`

```
⟦fn f(sig) ρ { s* }⟧ᴰ  (coroutine)
   ⇒ TypeDefn: typedef struct State__f { … } State__f;        (C-State)
   ⇒ UtilMacros (once per program):
        #define co__Begin       switch((*co__State).line) { case 0:;
        #define co__Finish      }
        #define co__Return(i,v) do { (*co__State).line = i; return v; case i:; } while (0)
   ⇒ FnDefn1: [static] ⟦ρ⟧ᵀ f(typeof(State__f *) co__State, ⟦sig⟧) { co__Begin
                 continue__scope:;  ⟦s*⟧ˢ  break__scope:;
              co__Finish }

Γ ⊢ yield e ⇝ co__Return(k, (⟦e⟧ᴱ))        k = 1, 2, 3, … in translation order      (C-Yield)
Γ ⊢ yield   ⇝ co__Return(k,)

Γ ⊢ coinit(s) ⇝ s.line = 0                  -- an ordinary assignment to member `line`   (C-Init)
```
The resume-point number `k` replaces `__LINE__` so each `case` label is unique. In Scythe the
state is declared as `s: *f` (`T-CoState`: a `State__f` value), initialised with `coinit(s)`,
and resumed with `f(&s, args)`:
```
state: *coroutineFn                       State__coroutineFn state;
coinit(state)                       ↦     state.line = 0;
value = coroutineFn(&state, 1)            auto value = coroutineFn(&state, 1);
```

### 7.4 `C-Sem` — what a coroutine *means*

Abstract semantics (to compare the C against): a coroutine state is `(ℓ, μ)` with resume point
`ℓ ∈ {0,1,…,n}` and hoisted locals `μ`.
```
resume(f, (ℓ, μ), args)  runs the body of f from point ℓ (0 = the start) with μ and the
fresh parameters `args`, until
   • yield e at point k  ⟹  result ⟦e⟧, new state (k, μ′)
   • end of body         ⟹  no result,  state unchanged  (ℓ is NOT reset; coinit restarts)
coinit(s):  s := (0, μ)
```
**Claim (simulation).** For every sequence of resumes, the C function returns the same
values and leaves the same `μ` as `resume`. *Why it holds:* (1) `case i:` inside `do…while` is
reached by `switch` on `line`, which is exactly "continue after point `i`"; (2) `line` is
written before every `return`; (3) a jump by `switch` may not skip an initialised
declaration, which is **why locals are hoisted into the state and `auto` is suppressed**;
(4) sibling scopes are never live simultaneously, so the `union` overlay preserves every
live variable; (5) parameters are not part of `μ`, so they correctly take their *new* values
on each resume. The proof obligation left open is `ty`: a hoisted local whose `ty` is
unknown (`void`) makes the generated C ill-formed (it does not change the meaning of
well-formed outputs).

---

## 8. Program assembly (`P-`)

The output is fixed-order sections, each wrapped in `// BEGIN SECTION: n` … `// END SECTION: n`:

```
⟦P⟧ = Imports · Utility Macros · C Macros · Type Declaration Macros · Type Definition Macros
    · Function Declaration Macros · Function Definition Macros · Externs · Aliases
    · Type Declarations · Function Declarations · Type Definitions · Global Variables
    · Function Definitions 0 · Function Definitions 1 · Lambdas · Exports
```

| item | section(s) |
|---|---|
| `import` | Imports |
| coroutine support macros | Utility Macros |
| `cmacro` | C Macros |
| generic `struct`/`union` | Type Declaration Macros, Type Definition Macros |
| generic `fn` | Function Declaration Macros, Function Definition Macros |
| `extern fn`, `extern x: τ` | Externs |
| `alias` | Aliases |
| `struct`/`union`, generic instantiation | Type Declarations (forward `typedef`), Type Definitions (body) |
| `fn` (non-generic), instantiation | Function Declarations (+`RetType__f`), Function Definitions 1 / 0 |
| global `x: τ`, `x = e` | Global Variables |
| lambda | Function Declarations, Lambdas |
| `export` | Exports (comment) |

Translation is two passes: pass 1 collects every `export` (so `D-Static` does not depend on
item order), pass 2 translates the items in source order.

**P-Order.** Because all declarations precede all definitions, and macro-based templates
are defined before their instantiations are expanded, **the order of top-level items in
Scythe source is irrelevant**: no forward declarations are needed. (`Function Definitions 0`
holds the instantiations of generic functions and precedes ordinary function definitions.)

---

## 9. What can be claimed

| | Claim | Status |
|---|---|---|
| P1 | `⟦·⟧` is total and deterministic on parsed programs; it never reports an error (all errors come from the parser or from the C compiler) | by construction |
| P2 | `E-Prec`: re-parsing the emitted expression gives the original tree | by the precedence table |
| P3 | **Declaration discipline**: in a non-coroutine function, every `auto x` is the *first* assignment to `x` along its scope chain; all later assignments in that chain are plain; names do not outlive their scope | by construction (scopes ↔ C blocks) |
| P4 | `P-Order`: item order is irrelevant | by section order |
| P5 | `C-Sem`: coroutine simulation | sketch above |
| P6 | Label uniqueness: `L(π)` is unique per function because paths are unique | holds, except the case in §10 item 3 |

**Not claimed.** Type safety, memory safety, termination, absence of undefined behaviour,
absence of C compile errors in the generated code (errors are reported by the C compiler
about *generated* code), capture in lambdas, exactness of `ty` (it is a heuristic used in
two places only).

---

## 10. Where the implementation differs from the rules (found by running `scc` + `gcc -std=c2x`)

All earlier deviations are fixed: array literals keep their closing brace and are declared with
an explicit array type; enum constants are emitted as `E__C`; aliases are expanded at every use
(`D-Alias`); externs are never `static`; macro pasting separates every `__` from the
parameters; blocks use their own path for `L_b` (no duplicate labels); `$` is not used in
generated names (§1); and the template macros are named `T__decl` / `T__defn` (lowercase kinds
can never equal an instantiation name, because type arguments are type names or built-in
types, never `decl` / `defn`).

Remaining points to confirm — the rules above describe the current behaviour:

1. An unindexed `break` in a non-loop scope leaves only that scope; an unindexed `continue`
   restarts it.
2. `import a.b` includes `a.h` and `b.h` separately.
3. A coroutine that runs off its end returns no value and keeps `line`.
4. Lambdas capture nothing.
5. Inside a coroutine, assigning an array literal to a hoisted local emits `state.arr = {…}`,
   which C does not allow (a brace list can only initialise a declaration).
