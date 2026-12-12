# duxlang issues found while porting Echo Escape (Odin + raylib -> dux + raylib)

Found porting `src/dux/` against `duxc` (duxlang @ `~/repos/duxlang`, raylib 6.2 via
pkg-config). Each item: what happened, the repro, and what the port had to do instead.

## Blocking / architecture-shaping

### 1. `global` of record type is refused in a library module
```
pub struct P { hp: i32 }
pub global p: P          // error[E0007]: a `global` whose type is not a primitive, a record or an array
```
The message is also wrong on its own terms: `P` *is* a record. The same
`global player: Player` in the `package main` file compiles, so a game can hold its
state in globals only in the one main file. Consequence for a multi-module game: all
mutable record state must live in a heap `*Game` threaded through every system call.
(`global p: *P` is accepted as a declaration, see #2 for why it still does not work.)

### 2. Library-module globals are not *places*: field writes through them fail
Inside a library module (and from importers):
```
p.hp += 1            // p: P global in this module -> E0007 "assigning to a field of a value"
pure.p.hp = 3        // through an import       -> same error
pure.arr[1].hp = 2   // arr: [P; 2] global      -> same error, plus `cannot find `pure` in this scope`
```
even auto-deref through a *pointer* global fails:
```
pub global p: *P
fn bump() { p.hp += 1 }   // E0007 "assigning to a field of a value"
```
Scalar and array-of-scalar globals work everywhere (`counter += 1`, `scores[0] = v`),
so only record/array-of-record element storage is missing. Local `*T` parameters
auto-deref fine, which is why the `*Game` parameter pattern works.

### 3. Two `#[c_include("same.h")]` in two modules produce *distinct* types
```
// state.dux: #[c_include("raylib.h")] mod rl;   pub fn set_pos(v: rl.Vector3)
// main.dux:  #[c_include("raylib.h")] mod rl;   state.set_pos(rl.Vector3{..})
error[E0201]: expected `state.rl.Vector3`, found `rl.Vector3`
```
A shared `pub mod rl;` re-export module (`gl.dux`) *does* unify the types — that is
the workable convention — but nothing says this in the diagnostics: the first error
is just "expected `state.rl.Vector3`". Suggest: dedupe c-import namespaces by
(header, flags) or by `#[c_pkgconfig]` identity, or at least point at the duplicate
include site.

### 4. `enum` values have no `==` without a hand-written `impl Eq`
```
if g.scene == Scene::Menu { }   // E0401: `==` asks `Eq` of a `state.Scene`, and no `impl` answers it
```
For payload-free C-tag-style enums (`Scene`, `EnemyType`, `UpgradeType`...) every
comparison site needs a full manual `impl Eq` with a `match` per pair. `==` on these
is exactly what game code writes constantly. `#[derive(Eq)]`-like sugar or an
automatic "small enum is Eq" rule would remove pages of boilerplate.

### 4b. **BLOCKER: a sum-type variant cannot be named from another module**
Neither spelling parses, in pattern or expression position:
```
match g.scene {
    state.Scene::Menu => ...   // E0005 "expected `=>` after the pattern of a `match` arm, found `.`"
    e::Scene::Menu => ...      // E0005 "expected `=>` after the pattern, found `::`"
}
g.scene = state.Scene::Play    // same parse failure in expression position
```
`shapes.Size { .. }` (qualified *struct* literal) works, and same-file `Scene::Menu`
works, but a qualified *variant* has no spelling. Consequence: **a sum type cannot
leave its module** — no other module can construct it, match it, or even assign it —
so any multi-module game must either put every use of every enum in one file, or
hand-roll an integer-code bridge (`scene_code`/`scene_from` + `SCENE_*` consts) that
throws the type away. This is the single largest wall hit in this port: enums are
advertised as Rust-shaped, but Rust's `module::Enum::Variant` path is exactly what is
missing. Suggest `module.Enum::Variant` in both pattern and expression position.

### 4c. A `match` over a sum type does not lower in value position
The minimal repro:
```
fn is_a(k: Kind) -> bool {
    result := match k { Kind::A => true, _ => false }   // binding disappears
    return result                                       // E0110 cannot find `result`
}
// also: `return match k { ... }` -> E0007 "returning this value is not supported",
// and `result: bool = match k { ... }` fails the same way as `:=`.
```
`match` as a value works over integers (`size := match x { 0..=4 => ... }` is a
fixture), and *statement*-position `match` over a sum dispatches fine, and
pattern-conditions (`if Kind::A := k`) work — so the one shape game code wants
most, "compute a thing per variant", is missing. Every `-> i32`/`-> f32` lookup
over an enum had to be rewritten as a chain of `if Variant := x { return .. }`.
The diagnostic (E0110 "cannot find `result`") points at the wrong line entirely.

### 4d. `return match ..` is not a supported return form at all
Even over integers. `x := match ..; return x` is required; see #4c — but that
form then trips #4c for sum scrutinees. Untyped literals in a `result := match`
also do not see the enclosing return type (float arms froze to `f64` and needed
an explicit `result: f32 = match`, integers to `i32`/`usize` annotations).

## Sharp edges (worked around)

### 5. C typedef aliases are not records in storage positions
`global cam: rl.Camera` fails with the #1 message, while `global cam: rl.Camera3D`
compiles. The typedef chain resolves for parameters and returns (`BeginMode3D(cam)`
accepts a `Camera3D` where the header says `Camera`) but not as the type of a
global/field. Had to hunt "which name is the record" through the typedef.

### 6. C `enum` constants land on their promoted integer type, not a shared type
raylib 6.2 declares `bool IsKeyDown(int key)` and `KeyboardKey` constants import as
`c_uint`, so every key press reads `rl.IsKeyDown(rl.KEY_W as c_int) as bool` —
two casts per call, ~100 times in this game. `as bool` for C `bool` returns is
D18-as-designed; the `c_uint`/`c_int` mismatch is the C enum import (D20) showing:
the constant's type is the *unsigned* promotion of the enum, the parameter is
whatever the header spelled. A `KEY_W` that is usable wherever a key is wanted
would be nicer.

### 7. raylib colors are `#define`s of compound literals — importer skips them all
`RAYWHITE`, `GREEN`, ... "the macro does not fold to a constant" (honest report from
`duxc cimports`, thank you). Every port defines its own `const X: rl.Color =
rl.Color { r: .., g: .., b: .., a: .. }`. Fine; noting it so the count is not a
surprise. (Compound-literal macros are the one macro family a game header leans on.)

### 8. Global of enum: no variant initializer
```
global scene: Scene = Scene::Menu   // E0007 "this `const` initialiser ... not supported yet"
```
Zero-tag (`= first variant`) is the only option at global scope. In this game Menu is
first, so `global scene: Scene` reads as intended by luck.

### 9. `duxc build` prints errors but the error text says "not supported by this
compiler build yet" for things the docs list as done
#1 and #2 report E0007 ("milestone limitation") although e2e fixtures cover record
globals in the main file; the message does not mention "library module" or "place",
so a porter can waste a loop thinking they mistyped the declaration. A pointer at
"library-module globals are read-as-value today" would help.

## Small notes

### 10. `std/math` has no `sin`/`cos`/`tan`
Angle math (`random_point_circle`) needs `#[c_include("math.h")]` and `cosf`/`sinf`.
Understandable (LLVM intrinsics exist); the stdlib carrying the trig a 2D/3D game
always needs would save a libclang round trip per project.

### 11. `List<T>` has ordered `remove` only
Game loops want swap-remove (`unordered_remove` in Odin). The port keeps a
`swap_remove` helper in `state.dux` built from `get`/`pop`/`remove`, which is
two allocations of logic per removal instead of one; a `List::swap_remove` would
be the natural companion of `remove`.

### 12. `for i, v in list.slice()` gives `i: usize`; index math with `i32` game
counters needs `as` at the seam. Working as designed, just note the volume in game
code (every loop that indexes an `i32`-keyed table).

### 13. Multi-line `r".."` raw strings work
(Positive result, since it was not obvious from the examples: the GLSL 100 light
shaders port as single raw literals, no concatenation dance.)

### 14. Variadic C calls and `string -> const char *` at the boundary are smooth
`rl.DrawText(rl.TextFormat(c"health %d", h), ..)` — the TextFormat-returns-char* /
DrawText-wants-char* chain needs no conversion calls at all. Worth keeping as a
showcase.

## Port architecture forced by the above

- One `gl`-style re-export (`state.dux` holds `pub mod rl;`) so C types unify (#3).
- All mutable game state in one `Game` record, heap-allocated in `init`, passed as
  `*Game` to every system (#1, #2).
- Scalar/timer state also lives in `Game` rather than module globals, so that a
  "die and loop" reset is one `start_run` over the record.
- Every enum lives in `state.dux`/`sound.dux` and crosses module boundaries as an
  `i32`/`usize` code with `*_CODE`/`*_from` bridges, because variants are nameless
  outside their module (#4b). All `match`es over game enums sit in the owning module.
- `impl Eq` is not even reachable as a workaround for #4b — the trait cannot be
  applied where the variant cannot be spelled.
