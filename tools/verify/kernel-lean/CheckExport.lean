import Lean

/-!
Independent Lean 4 C++ kernel rechecker and bundle auditor for `lean4export`
v3.1.0 NDJSON files (including files emitted by `blood-check-proof --export-lean`).

Security invariants:
1. Replays every declaration from scratch into a brand-new empty
   `Lean.Kernel.Environment` (`mkEmptyEnvironment (trustLevel := 0)`) through
   `env.addDeclCore 0 4096 d none`, rejecting `unsafe`/`partial` items and
   ignoring exported `quot` types and `inductive` recursors/flags so Lean's C++
   kernel re-derives them from scratch.
2. **Foundation anchoring (prevents forged `propext : False`, fake `Nat.add`,
   and empty `String`):** loads Lean's real compiled `Init` `.olean` (plus any
   repeatable `--anchor-module MOD` on `LEAN_PATH`) and verifies every exported
   declaration whose name appears in the reference environment matches its real
   kind, `levelParams`, `numParams`/`numIndices`, constructors, `type`, and
   (for `def`) `value` (modulo `mdata`, binder names/info, and `letE.nondep`,
   since `lean4export` v3.1.0 emits `nondep: false`). With `--strict-anchor`,
   any declaration not matching a caller-supplied `--allow-unanchored-prefix P`
   must exist in the reference `.olean` environment.
3. **Structural axiom gate:** matches allowed axioms by structural `Lean.Name`
   (never `Name.toString`), unconditionally rejects `sorryAx`,
   `Lean.ofReduceBool`, `Lean.ofReduceNat`, and `Lean.trustCompiler`, and
   requires every standard axiom to match `Init`'s exact type and `levelParams`.
4. **Strict framing:** requires `meta` on line 1 (only once, format `3.1.0` or
   `3.0.0`), rejects unknown top-level record keys, validates uniform
   `levelParams`/`numParams` across mutual inductive types, and rejects empty
   (0-declaration) bundles.
5. **`CheckContracts` boundary & headlines:** checks any `--headline` /
   `--headlines-file` entries (including paired non-vacuity `sat_prop` shapes),
   optionally requires positive-witness `Contracts.<sym>.satisfiable` theorems
   for every `Specs.<sym>.post` (`--require-sat`, `--expect-contracts M`), and
   runs an independent transitive-closure check over `--spec-prefix` (default
   `Specs`), `--contract-prefix` (default `Contracts`), and headline roots
   forbidding `Proofs`, `proofs`, `lib`, `test`, `Lean`, any extra
   `--forbid-prefix`, and `opaque` (plus 0 axioms in spec prefixes).
-/

open Lean

private def getObj (j : Json) (k : String) : IO Json :=
  match j.getObjVal? k with
  | .ok v => pure v
  | .error e => throw (IO.userError s!"missing key '{k}': {e}")

private def getNat (j : Json) (k : String) : IO Nat := do
  match (← getObj j k).getNat? with
  | .ok n => pure n
  | .error e => throw (IO.userError s!"key '{k}' not nat: {e}")

private def getBool (j : Json) (k : String) : IO Bool := do
  match (← getObj j k).getBool? with
  | .ok b => pure b
  | .error e => throw (IO.userError s!"key '{k}' not bool: {e}")

private def getStr (j : Json) (k : String) : IO String := do
  match (← getObj j k).getStr? with
  | .ok s => pure s
  | .error e => throw (IO.userError s!"key '{k}' not str: {e}")

private def getNatArr (j : Json) (k : String) : IO (Array Nat) := do
  match (← getObj j k).getArr? with
  | .ok a => a.mapM fun x => match x.getNat? with
      | .ok n => pure n
      | .error e => throw (IO.userError s!"array elem not nat: {e}")
  | .error e => throw (IO.userError s!"key '{k}' not array: {e}")

private def checkOnlyKeys (j : Json) (allowed : List String) (lineNo : Nat) : IO Unit := do
  let .ok obj := j.getObj? | throw (IO.userError s!"line {lineNo}: expected JSON object")
  for (k, _) in obj.toList do
    if !allowed.contains k then
      throw (IO.userError s!"line {lineNo}: unexpected JSON key '{k}'")

private def parseBI (s : String) : IO BinderInfo :=
  match s with
  | "default" => pure .default
  | "implicit" => pure .implicit
  | "strictImplicit" => pure .strictImplicit
  | "instImplicit" => pure .instImplicit
  | _ => throw (IO.userError s!"bad binderInfo: {s}")

private def parseHints (j : Json) : IO ReducibilityHints :=
  match j with
  | .str "opaque" => pure .opaque
  | .str "abbrev" => pure .abbrev
  | .obj _ => do pure (.regular (← getNat j "regular").toUInt32)
  | _ => throw (IO.userError s!"bad hints: {j}")

private def dottedName (s : String) : Name :=
  (s.splitOn ".").foldl (fun acc p => .str acc p) .anonymous

private def isNeverAllowedAxiom (n : Name) : Bool :=
  n == `sorryAx || n == `Lean.ofReduceBool || n == `Lean.ofReduceNat || n == `Lean.trustCompiler

private def isStdAxiom (n : Name) : Bool :=
  n == `propext || n == `Quot.sound || n == `Classical.choice

/-- Structural expression equality modulo `mdata`, binder names/info, and `letE.nondep`. -/
private partial def exprEqModMeta (a b : Expr) : Bool :=
  if Expr.eqv a b then true else
  match a, b with
  | .mdata _ x, y => exprEqModMeta x y
  | x, .mdata _ y => exprEqModMeta x y
  | .app f1 x1, .app f2 x2 => exprEqModMeta f1 f2 && exprEqModMeta x1 x2
  | .lam _ t1 b1 _, .lam _ t2 b2 _ => exprEqModMeta t1 t2 && exprEqModMeta b1 b2
  | .forallE _ t1 b1 _, .forallE _ t2 b2 _ => exprEqModMeta t1 t2 && exprEqModMeta b1 b2
  | .letE _ t1 v1 b1 _, .letE _ t2 v2 b2 _ =>
      exprEqModMeta t1 t2 && exprEqModMeta v1 v2 && exprEqModMeta b1 b2
  | .proj s1 i1 e1, .proj s2 i2 e2 => s1 == s2 && i1 == i2 && exprEqModMeta e1 e2
  | _, _ => false

private def addChecked (env : Kernel.Environment) (d : Declaration) (label : String) : IO Kernel.Environment :=
  -- Match Lean.Kernel.Environment.Replay.addDecl (maxHeartbeats = 0 across a whole-bundle replay,
  -- avoiding cumulative single-command timeout while keeping maxRecDepth = 4096 and full kernel TC).
  match env.addDeclCore 0 4096 d none with
  | .ok env' => pure env'
  | .error ex => do
      let msg ← (ex.toMessageData {}).toString
      throw (IO.userError s!"Lean kernel REJECTED {label}: {msg}")

private def stripSuffix? (s suf : String) : Option String :=
  if s.endsWith suf then some ((s.dropEnd suf.length).toString) else none

private def stripPrefix? (s pre : String) : Option String :=
  if s.startsWith pre then some ((s.drop pre.length).toString) else none

private partial def peelExists (e : Expr) (fuel : Nat := 64) : Expr :=
  if fuel == 0 then e else
  let args := e.getAppArgs
  if e.getAppFn.isConstOf `Exists && args.size == 2 then
    match args[1]! with
    | .lam _ _ body _ => peelExists body (fuel - 1)
    | _ => e
  else e

private partial def flattenAnd (e : Expr) (acc : Array Expr := #[]) : Array Expr :=
  let args := e.getAppArgs
  if e.getAppFn.isConstOf `And && args.size == 2 then
    flattenAnd args[1]! (flattenAnd args[0]! acc)
  else
    acc.push e

private def countPi : Expr → Nat
  | .forallE _ _ b _ => 1 + countPi b
  | _ => 0

private def checkSatShape (env : Kernel.Environment) (sym : String) (sval : Expr) : IO Unit := do
  let preN := dottedName s!"Specs.{sym}.pre"
  let postN := dottedName s!"Specs.{sym}.post"
  let some preCi := env.find? preN | throw (IO.userError s!"missing {preN}")
  let some postCi := env.find? postN | throw (IO.userError s!"missing {postN}")
  let preAr := countPi preCi.type
  let postAr := countPi postCi.type
  let conjs := flattenAnd (peelExists sval)
  let mut pres : Array (Array Expr) := #[]
  let mut posts : Array (Array Expr) := #[]
  for c in conjs do
    let fn := c.getAppFn; let args := c.getAppArgs
    if fn.isConstOf preN && args.size == preAr then pres := pres.push args
    else if fn.isConstOf postN && args.size == postAr && postAr >= preAr then posts := posts.push args
  let ok := pres.any fun pa => posts.any fun qa =>
    (List.range preAr).all fun k => Expr.eqv pa[k]! qa[k]!
  if !ok then
    throw (IO.userError s!"Contracts.{sym}.satisfiable does not positively assert both {preN} and {postN} on matching inputs")

private def directDeps (ci : ConstantInfo) : NameSet :=
  let base := ci.type.getUsedConstantsAsSet
  match ci with
  | .defnInfo i => base.union i.value.getUsedConstantsAsSet
  | .opaqueInfo i => base.union i.value.getUsedConstantsAsSet
  | .inductInfo i => i.ctors.foldl (fun s c => s.insert c) (i.all.foldl (fun s m => s.insert m) base)
  | .ctorInfo i => base.insert i.induct
  | .recInfo i => i.rules.foldl (fun s r => s.union r.rhs.getUsedConstantsAsSet) (i.all.foldl (fun s m => s.insert m) base)
  | .thmInfo _ | .axiomInfo _ | .quotInfo _ => base

private def bfs (env : Kernel.Environment) (roots : Array Name) : Std.HashSet Name := Id.run do
  let mut vis : Std.HashSet Name := {}
  let mut stk := roots
  while !stk.isEmpty do
    let cur := stk.back!; stk := stk.pop
    if vis.contains cur then continue
    vis := vis.insert cur
    if let some ci := env.find? cur then
      for d in directDeps ci do
        if !vis.contains d then stk := stk.push d
  return vis

private def checkHeadline (env : Kernel.Environment) (propN thmN : Name) : IO Expr := do
  let some (.defnInfo pi) := env.find? propN | throw (IO.userError s!"missing/non-def headline Prop {propN}")
  if !pi.levelParams.isEmpty then throw (IO.userError s!"headline {propN} has universe params")
  if pi.type != .sort .zero then throw (IO.userError s!"headline {propN} does not have type Prop")
  let some (.thmInfo ti) := env.find? thmN | throw (IO.userError s!"missing/non-thm headline proof {thmN}")
  if !ti.levelParams.isEmpty then throw (IO.userError s!"headline proof {thmN} has universe params")
  if ti.type != .const propN [] then
    throw (IO.userError s!"headline proof {thmN} type is {ti.type}, expected {propN}")
  pure pi.value

private def parseHeadlineSpec (s : String) : IO (Name × Name × Option (Name × Name)) := do
  match s.splitOn ":" with
  | [p, t] =>
    if p.isEmpty || t.isEmpty then throw (IO.userError s!"bad headline '{s}'")
    pure (dottedName p, dottedName t, none)
  | [p, t, sp, st] =>
    if p.isEmpty || t.isEmpty || sp.isEmpty || st.isEmpty then throw (IO.userError s!"bad headline '{s}'")
    pure (dottedName p, dottedName t, some (dottedName sp, dottedName st))
  | _ => throw (IO.userError s!"bad headline '{s}'")

def main (args : List String) : IO Unit := do
  let path :: rest := args | throw (IO.userError
    "usage: CheckExport <file.ndjson> [--no-axioms] [--allow-axiom NAME] [--anchor-module MOD] [--strict-anchor] [--allow-unanchored-prefix P] [--spec-prefix P] [--contract-prefix P] [--forbid-prefix P] [--require-sat] [--expect-contracts M] [--headline SPEC] [--headlines-file PATH]")
  let mut allowed : List Name := [`propext, `Quot.sound, `Classical.choice]
  let mut customAx := false
  let mut anchorMods : Array Name := #[`Init]
  let mut strictNs := false
  let mut unanchoredPrefs : Array Name := #[]
  let mut specPrefs : Array Name := #[`Specs]
  let mut customSpec := false
  let mut contractPrefs : Array Name := #[`Contracts]
  let mut customContract := false
  let mut reqSat := false
  let mut expectContracts : Option Nat := none
  let mut forbidPrefs : Array Name := #[`proofs, `Proofs, `lib, `test, `Lean]
  let mut headlines : Array (Name × Name × Option (Name × Name)) := #[]
  let mut it := rest
  while !it.isEmpty do
    match it with
    | "--no-axioms" :: tl => allowed := []; customAx := true; it := tl
    | "--allow-axiom" :: nm :: tl =>
        if !customAx then allowed := []; customAx := true
        let n := dottedName nm
        if isNeverAllowedAxiom n then throw (IO.userError s!"cannot allow forbidden axiom {n}")
        allowed := n :: allowed; it := tl
    | "--anchor-module" :: m :: tl =>
        anchorMods := anchorMods.push (dottedName m); it := tl
    | "--strict-anchor" :: tl =>
        strictNs := true; it := tl
    | "--allow-unanchored-prefix" :: p :: tl =>
        unanchoredPrefs := unanchoredPrefs.push (dottedName p); it := tl
    | "--spec-prefix" :: p :: tl =>
        if !customSpec then specPrefs := #[]; customSpec := true
        specPrefs := specPrefs.push (dottedName p); it := tl
    | "--contract-prefix" :: p :: tl =>
        if !customContract then contractPrefs := #[]; customContract := true
        contractPrefs := contractPrefs.push (dottedName p); it := tl
    | "--require-sat" :: tl => reqSat := true; it := tl
    | "--expect-contracts" :: s :: tl =>
        let some n := s.toNat? | throw (IO.userError s!"bad --expect-contracts {s}")
        expectContracts := some n; it := tl
    | "--forbid-prefix" :: p :: tl => forbidPrefs := forbidPrefs.push (dottedName p); it := tl
    | "--headline" :: s :: tl => headlines := headlines.push (← parseHeadlineSpec s); it := tl
    | "--headlines-file" :: fp :: tl =>
        let txt ← IO.FS.readFile fp
        for raw in txt.splitOn "\n" do
          let ln := raw.trimAscii.toString
          if ln.isEmpty || ln.startsWith "#" then continue
          headlines := headlines.push (← parseHeadlineSpec ln)
        it := tl
    | x :: _ => throw (IO.userError s!"unknown arg: {x}")
    | [] => break

  initSearchPath (← findSysroot)
  let refEnv ← importModules (anchorMods.map fun m => { module := m }) {} (trustLevel := 0)

  let mut env : Kernel.Environment := (← mkEmptyEnvironment (trustLevel := 0)).toKernelEnv
  let mut names : Array Name := #[.anonymous]
  let mut levels : Array Level := #[.zero]
  let mut exprs : Array Expr := #[]
  let mut order : Array Name := #[]
  let mut decls : Nat := 0
  let mut anchored : Nat := 0
  let mut axioms : Array Name := #[]
  let mut quotDone := false
  let mut sawMeta := false
  let mut lineNo : Nat := 0

  let checkAnchor (nm : Name) (ok : ConstantInfo → Bool) : IO Bool := do
    match refEnv.find? nm with
    | some ci =>
      if !(ok ci) then
        throw (IO.userError s!"ANCHOR MISMATCH: exported `{nm}` disagrees with reference .olean")
      pure true
    | none =>
      if strictNs && !(unanchoredPrefs.any (·.isPrefixOf nm)) then
        throw (IO.userError s!"UNANCHORED declaration `{nm}` outside allowed bundle namespaces")
      pure false

  let h ← IO.FS.Handle.mk path .read
  repeat do
    let line ← h.getLine
    if line.isEmpty then break
    lineNo := lineNo + 1
    let trimmed := line.trimAscii.toString
    if trimmed.isEmpty then throw (IO.userError s!"line {lineNo}: blank line in NDJSON")
    let j ← match Json.parse trimmed with
      | .ok v => pure v
      | .error e => throw (IO.userError s!"line {lineNo}: JSON error: {e}")
    if let .ok mo := j.getObjVal? "meta" then
      if sawMeta || lineNo != 1 then throw (IO.userError s!"line {lineNo}: unexpected `meta` line")
      checkOnlyKeys j ["meta"] lineNo
      let fmt ← getObj mo "format"
      let fv ← getStr fmt "version"
      if fv != "3.1.0" && fv != "3.0.0" then
        throw (IO.userError s!"line {lineNo}: unsupported format version '{fv}'")
      sawMeta := true
      continue
    if !sawMeta then throw (IO.userError s!"line {lineNo}: missing initial `meta` header")
    if let .ok idxJ := j.getObjVal? "in" then
      let .ok idx := idxJ.getNat? | throw (IO.userError s!"line {lineNo}: bad in")
      if idx != names.size then throw (IO.userError s!"line {lineNo}: non-seq in {idx}")
      if let .ok so := j.getObjVal? "str" then
        checkOnlyKeys j ["in", "str"] lineNo
        names := names.push (.str names[← getNat so "pre"]! (← getStr so "str"))
      else if let .ok no := j.getObjVal? "num" then
        checkOnlyKeys j ["in", "num"] lineNo
        names := names.push (.num names[← getNat no "pre"]! (← getNat no "i"))
      else throw (IO.userError s!"line {lineNo}: bad name")
    else if let .ok idxJ := j.getObjVal? "il" then
      let .ok idx := idxJ.getNat? | throw (IO.userError s!"line {lineNo}: bad il")
      if idx != levels.size then throw (IO.userError s!"line {lineNo}: non-seq il {idx}")
      if (j.getObjVal? "succ").isOk then
        checkOnlyKeys j ["il", "succ"] lineNo
        levels := levels.push (.succ levels[← getNat j "succ"]!)
      else if (j.getObjVal? "max").isOk then
        checkOnlyKeys j ["il", "max"] lineNo
        let a ← getNatArr j "max"
        if a.size != 2 then throw (IO.userError s!"line {lineNo}: max expects 2 args")
        levels := levels.push (.max levels[a[0]!]! levels[a[1]!]!)
      else if (j.getObjVal? "imax").isOk then
        checkOnlyKeys j ["il", "imax"] lineNo
        let a ← getNatArr j "imax"
        if a.size != 2 then throw (IO.userError s!"line {lineNo}: imax expects 2 args")
        levels := levels.push (.imax levels[a[0]!]! levels[a[1]!]!)
      else if (j.getObjVal? "param").isOk then
        checkOnlyKeys j ["il", "param"] lineNo
        levels := levels.push (.param names[← getNat j "param"]!)
      else throw (IO.userError s!"line {lineNo}: bad level")
    else if let .ok idxJ := j.getObjVal? "ie" then
      let .ok idx := idxJ.getNat? | throw (IO.userError s!"line {lineNo}: bad ie")
      if idx != exprs.size then throw (IO.userError s!"line {lineNo}: non-seq ie {idx}")
      let e : Expr ←
        if (j.getObjVal? "bvar").isOk then checkOnlyKeys j ["ie", "bvar"] lineNo; pure (.bvar (← getNat j "bvar"))
        else if (j.getObjVal? "sort").isOk then checkOnlyKeys j ["ie", "sort"] lineNo; pure (.sort levels[← getNat j "sort"]!)
        else if let .ok co := j.getObjVal? "const" then
          checkOnlyKeys j ["ie", "const"] lineNo
          pure (.const names[← getNat co "name"]! ((← getNatArr co "us").toList.map (levels[·]!)))
        else if let .ok ao := j.getObjVal? "app" then
          checkOnlyKeys j ["ie", "app"] lineNo
          pure (.app exprs[← getNat ao "fn"]! exprs[← getNat ao "arg"]!)
        else if let .ok lo := j.getObjVal? "lam" then
          checkOnlyKeys j ["ie", "lam"] lineNo
          pure (.lam names[← getNat lo "name"]! exprs[← getNat lo "type"]! exprs[← getNat lo "body"]! (← parseBI (← getStr lo "binderInfo")))
        else if let .ok po := j.getObjVal? "forallE" then
          checkOnlyKeys j ["ie", "forallE"] lineNo
          pure (.forallE names[← getNat po "name"]! exprs[← getNat po "type"]! exprs[← getNat po "body"]! (← parseBI (← getStr po "binderInfo")))
        else if let .ok lo := j.getObjVal? "letE" then
          checkOnlyKeys j ["ie", "letE"] lineNo
          let nd ← match lo.getObjVal? "nondep" with
            | .ok v => match v.getBool? with | .ok b => pure b | .error e => throw (IO.userError e)
            | .error _ => pure false
          pure (.letE names[← getNat lo "name"]! exprs[← getNat lo "type"]! exprs[← getNat lo "value"]! exprs[← getNat lo "body"]! nd)
        else if let .ok po := j.getObjVal? "proj" then
          checkOnlyKeys j ["ie", "proj"] lineNo
          pure (.proj names[← getNat po "typeName"]! (← getNat po "idx") exprs[← getNat po "struct"]!)
        else if (j.getObjVal? "natVal").isOk then
          checkOnlyKeys j ["ie", "natVal"] lineNo
          let s ← getStr j "natVal"
          let some n := s.toNat? | throw (IO.userError s!"line {lineNo}: bad natVal")
          pure (.lit (.natVal n))
        else if (j.getObjVal? "strVal").isOk then
          checkOnlyKeys j ["ie", "strVal"] lineNo
          pure (.lit (.strVal (← getStr j "strVal")))
        else throw (IO.userError s!"line {lineNo}: bad expr")
      exprs := exprs.push e
    else if let .ok ao := j.getObjVal? "axiom" then
      checkOnlyKeys j ["axiom"] lineNo
      let nm := names[← getNat ao "name"]!
      let lps := (← getNatArr ao "levelParams").toList.map (names[·]!)
      let ty := exprs[← getNat ao "type"]!
      if (← getBool ao "isUnsafe") then throw (IO.userError s!"unsafe axiom {nm}")
      if isNeverAllowedAxiom nm then throw (IO.userError s!"forbidden axiom {nm}")
      if !allowed.contains nm then throw (IO.userError s!"disallowed axiom {nm}")
      let hit ← checkAnchor nm fun ci => match ci with
        | .axiomInfo i => lps == i.levelParams && exprEqModMeta ty i.type
        | _ => false
      if isStdAxiom nm && !hit then
        throw (IO.userError s!"standard axiom {nm} missing from reference Init environment")
      if hit then anchored := anchored + 1
      env ← addChecked env (.axiomDecl { name := nm, levelParams := lps, type := ty, isUnsafe := false }) nm.toString
      axioms := axioms.push nm; order := order.push nm; decls := decls + 1
    else if let .ok do_ := j.getObjVal? "def" then
      checkOnlyKeys j ["def"] lineNo
      let nm := names[← getNat do_ "name"]!
      let lps := (← getNatArr do_ "levelParams").toList.map (names[·]!)
      let ty := exprs[← getNat do_ "type"]!
      let val := exprs[← getNat do_ "value"]!
      let hints ← parseHints (← getObj do_ "hints")
      let safety ← getStr do_ "safety"
      if safety != "safe" then throw (IO.userError s!"non-safe def {nm}: {safety}")
      if (← checkAnchor nm fun ci => match ci with
          | .defnInfo i => lps == i.levelParams && exprEqModMeta ty i.type && exprEqModMeta val i.value
          | _ => false) then anchored := anchored + 1
      env ← addChecked env (.defnDecl { name := nm, levelParams := lps, type := ty, value := val, hints, safety := .safe }) nm.toString
      order := order.push nm; decls := decls + 1
    else if let .ok to_ := j.getObjVal? "thm" then
      checkOnlyKeys j ["thm"] lineNo
      let nm := names[← getNat to_ "name"]!
      let lps := (← getNatArr to_ "levelParams").toList.map (names[·]!)
      let ty := exprs[← getNat to_ "type"]!
      let val := exprs[← getNat to_ "value"]!
      if (← checkAnchor nm fun ci => match ci with
          | .thmInfo i => lps == i.levelParams && exprEqModMeta ty i.type
          | _ => false) then anchored := anchored + 1
      env ← addChecked env (.thmDecl { name := nm, levelParams := lps, type := ty, value := val }) nm.toString
      order := order.push nm; decls := decls + 1
    else if let .ok oo := j.getObjVal? "opaque" then
      checkOnlyKeys j ["opaque"] lineNo
      let nm := names[← getNat oo "name"]!
      let lps := (← getNatArr oo "levelParams").toList.map (names[·]!)
      let ty := exprs[← getNat oo "type"]!
      let val := exprs[← getNat oo "value"]!
      if (← getBool oo "isUnsafe") then throw (IO.userError s!"unsafe opaque {nm}")
      if (← checkAnchor nm fun ci => match ci with
          | .opaqueInfo i => lps == i.levelParams && exprEqModMeta ty i.type
          | _ => false) then anchored := anchored + 1
      env ← addChecked env (.opaqueDecl { name := nm, levelParams := lps, type := ty, value := val, isUnsafe := false }) nm.toString
      order := order.push nm; decls := decls + 1
    else if let .ok qo := j.getObjVal? "quot" then
      checkOnlyKeys j ["quot"] lineNo
      let qn := names[← getNat qo "name"]!
      if qn != `Quot && qn != `Quot.mk && qn != `Quot.lift && qn != `Quot.ind then
        throw (IO.userError s!"line {lineNo}: unexpected quot name {qn}")
      if !quotDone then
        env ← addChecked env .quotDecl "Quot"
        quotDone := true; decls := decls + 1
    else if let .ok io := j.getObjVal? "inductive" then
      checkOnlyKeys j ["inductive"] lineNo
      let .ok ts := (← getObj io "types").getArr? | throw (IO.userError "bad types")
      if ts.isEmpty then throw (IO.userError s!"line {lineNo}: empty inductive")
      let .ok cs := (← getObj io "ctors").getArr? | throw (IO.userError "bad ctors")
      let mut cmap : NameMap Expr := {}
      for c in cs do
        if (← getBool c "isUnsafe") then throw (IO.userError "unsafe ctor")
        cmap := cmap.insert names[← getNat c "name"]! exprs[← getNat c "type"]!
      let lps := (← getNatArr ts[0]! "levelParams").toList.map (names[·]!)
      let np ← getNat ts[0]! "numParams"
      let mut itypes : List InductiveType := []
      for t in ts do
        if (← getBool t "isUnsafe") then throw (IO.userError "unsafe inductive")
        let tlps := (← getNatArr t "levelParams").toList.map (names[·]!)
        let tnp ← getNat t "numParams"
        let tni ← getNat t "numIndices"
        if tlps != lps || tnp != np then
          throw (IO.userError s!"line {lineNo}: inconsistent mutual inductive levelParams/numParams")
        let tn := names[← getNat t "name"]!
        let tty := exprs[← getNat t "type"]!
        let cns := (← getNatArr t "ctors").toList.map (names[·]!)
        let ctors := cns.map fun cn => ({ name := cn, type := cmap.get! cn } : Constructor)
        if (← checkAnchor tn fun ci => match ci with
            | .inductInfo i =>
              tlps == i.levelParams && tnp == i.numParams && tni == i.numIndices &&
              exprEqModMeta tty i.type && cns == i.ctors &&
              ctors.all fun ct => match refEnv.find? ct.name with
                | some (.ctorInfo cci) => exprEqModMeta ct.type cci.type
                | _ => false
            | _ => false) then anchored := anchored + 1
        itypes := itypes ++ [{ name := tn, type := tty, ctors }]
        order := order.push tn
      env ← addChecked env (.inductDecl lps np itypes false) itypes.head!.name.toString
      decls := decls + 1
    else
      throw (IO.userError s!"line {lineNo}: unknown record")

  if decls == 0 then
    throw (IO.userError "empty NDJSON bundle (0 declarations)")

  -- Explicit headlines + boundary roots
  let mut hlRoots : Array Name := #[]
  for (pn, tn, sat?) in headlines do
    let _ ← checkHeadline env pn tn
    hlRoots := hlRoots.push pn
    if let some (sp, st) := sat? then
      let sval ← checkHeadline env sp st
      hlRoots := hlRoots.push sp
      let ps := pn.toString
      let mut checkedSpec := false
      if let some rest := stripPrefix? ps "Contracts." then
        if let some sym := stripSuffix? rest ".verified" then
          if (env.find? (dottedName s!"Specs.{sym}.pre")).isSome then
            checkSatShape env sym sval
            checkedSpec := true
      if !checkedSpec then
        if sval == .const `True [] then
          throw (IO.userError s!"satisfiable Prop {sp} for {pn} is trivially True")
        let pReach := bfs env #[pn]
        let logic : List Name := [`True, `False, `And, `Or, `Not, `Exists, `Eq, `Iff, `True.intro, `Eq.refl]
        let shared := sval.getUsedConstantsAsSet.toList.any fun c => !logic.contains c && pReach.contains c
        if !shared then
          throw (IO.userError s!"satisfiable Prop {sp} shares no non-logical constant with {pn}")

  -- Independent CheckContracts transitive closure over spec/contract prefixes + headlines
  let specRoots := order.filter fun n => specPrefs.any (·.isPrefixOf n)
  let stmtRoots := (order.filter fun n => specPrefs.any (·.isPrefixOf n) || contractPrefs.any (·.isPrefixOf n)) ++ hlRoots
  for n in bfs env specRoots do
    if let some (.axiomInfo _) := env.find? n then
      throw (IO.userError s!"BOUNDARY: Specs.* transitively reaches axiom {n}")
  for n in bfs env stmtRoots do
    if forbidPrefs.any (·.isPrefixOf n) then
      throw (IO.userError s!"BOUNDARY: statement/headline transitively reaches forbidden {n}")
    match env.find? n with
    | some (.opaqueInfo _) => throw (IO.userError s!"BOUNDARY: statement/headline transitively reaches opaque {n}")
    | some (.axiomInfo _) =>
      if !allowed.contains n || isNeverAllowedAxiom n then
        throw (IO.userError s!"BOUNDARY: statement/headline transitively reaches disallowed axiom {n}")
    | _ => pure ()

  let mut contractCnt := 0
  let mut satCnt := 0
  if reqSat || expectContracts.isSome then
    for nm in order do
      if let some rest := stripPrefix? nm.toString "Specs." then
        if let some sym := stripSuffix? rest ".post" then
          contractCnt := contractCnt + 1
          let sp := dottedName s!"Contracts.{sym}.satisfiable"
          let st := dottedName s!"Proofs.{sym}.satisfiable"
          if (env.find? sp).isSome || reqSat then
            let sval ← checkHeadline env sp st
            checkSatShape env sym sval
            satCnt := satCnt + 1
    if let some ec := expectContracts then
      if contractCnt != ec then
        throw (IO.userError s!"BOUNDARY: expected {ec} Specs.*.post contracts, found {contractCnt}")

  IO.println s!"LEAN_KERNEL_OK lines={lineNo} decls={decls} anchored={anchored} contracts={contractCnt} sat={satCnt} headlines={headlines.size} axioms={axioms.toList}"
