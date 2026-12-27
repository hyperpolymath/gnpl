-- SPDX-License-Identifier: MPL-2.0
-- SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
import Gnpl

open Gnpl Lean

private def emit (j : Json) : IO Unit := IO.println j.compress

private def inputError (message : String) : IO UInt32 := do
  emit (Json.mkObj [("status", toJson ("input-error" : String)), ("message", toJson message)])
  return 2

private def loadInputs (evidencePath projectionPath : String) : IO (Except String (Fabula × Projection)) := do
  try
    let evidence ← IO.FS.readFile evidencePath
    let projection ← IO.FS.readFile projectionPath
    return do
      let fabula ← Wire.decodeFabula evidence
      let plan ← Surface.parse projection
      pure (fabula, plan)
  catch e => return .error e.toString

/-- The helper is installed beside this binary. Never resolve it via PATH.
    A failed import is an input error, never an empty or previous snapshot. -/
private def fromJournal (db rev projectionPath : String) : IO UInt32 := do
  try
    let some dir := (← IO.appPath).parent
      | return ← inputError "Cannot locate gnpl-snapshot"
    let result ← IO.Process.output {
      cmd := (dir / "gnpl-snapshot").toString
      args := #[db, rev] }
    if result.exitCode != 0 then
      return ← inputError s!"Lithoglyph import failed: {result.stderr.trim}"
    let .ok f := Wire.decodeFabula result.stdout
      | return ← inputError "Invalid Lithoglyph snapshot"
    let projection ← IO.FS.readFile projectionPath
    match Surface.parse projection with
    | .error message => inputError message
    | .ok p =>
      match narrate f p with
      | .ok a => emit (Wire.accountToJson a); return 0
      | .error refusal =>
        emit <| Json.mkObj [
          ("snapshot", toJson f.snapshot), ("revision", toJson f.revision),
          ("status", toJson ("refused" : String)), ("evidence", toJson refusal.evidenceId),
          ("code", toJson (Wire.Refusal.codeName refusal.code))]
        return 1
  catch _ => inputError "Cannot read Lithoglyph input or run gnpl-snapshot"

private def run (f : Fabula) (p : Projection) (withdrawId : Option String) : IO UInt32 := do
  match narrate f p with
  | .error refusal => emit (Wire.refusalToJson refusal); return 1
  | .ok before =>
    match withdrawId with
    | none => emit (Wire.accountToJson before); return 0
    | some id =>
      match withdraw f id with
      | .error refusal => emit (Wire.refusalToJson refusal); return 1
      | .ok changed =>
        let (status, after, code) := match narrate changed p with
          | .ok account => ("preserved", Wire.accountToJson account, 0)
          | .error refusal => ("invalidated", Wire.refusalToJson refusal, 1)
        emit (Json.mkObj [
          ("format", toJson ("gnpl-counterfactual-v1" : String)),
          ("status", toJson status), ("withdrawnEvidence", toJson id),
          ("before", Wire.accountToJson before), ("after", after)])
        return code.toUInt32

def main (args : List String) : IO UInt32 := do
  if let ["narrate", "--lithoglyph", db, "--revision", rev, "--projection", p] := args then
    return ← fromJournal db rev p
  let params := match args with
    | ["narrate", "--evidence", e, "--projection", p] => some (e, p, none)
    | ["counterfactual", "--evidence", e, "--projection", p, "--withdraw", id] =>
        some (e, p, some id)
    | _ => none
  let some (e, p, withdrawal) := params
    | inputError "Usage: gnpl narrate --evidence FILE --projection FILE | gnpl narrate --lithoglyph DB --revision N|latest --projection FILE | gnpl counterfactual --evidence FILE --projection FILE --withdraw ID"
  match ← loadInputs e p with
  | .error message => inputError message
  | .ok (f, plan) => run f plan withdrawal
