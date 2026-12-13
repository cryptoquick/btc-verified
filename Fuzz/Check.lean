import Fuzz.Build
import Fuzz.Progress
import Fuzz.Seeds

/-!
  # Bounded public-ABI kernel conformance

  Prepare reusable binaries separately from replaying inputs. Mutation starts
  from `.lake/conformance/corpus` when that shared directory exists; a missing
  directory is an explicit fresh-seed fallback. `--fresh-seed` or
  `BTC_VERIFIED_FRESH_SEED` starts empty instead and does not write the
  shared directory. After a successful campaign that is not a fresh seed,
  the harness merges and minimizes discoveries back into the shared corpus,
  then keeps a path-sorted prefix within 256 files and 1 MiB.
  Check the disagreement detector is live. Reports survive failed phases.
  This is bounded experimental evidence, not a theorem or a replacement for
  Lean-side proofs.
-/

open System Lean Lake Conformance

/-- Command to prepare a complete harness before starting a campaign. -/
private def buildCommand := "nix develop -c lake build kernel-conformance"

/-- Command-line usage for a campaign or replay against a prepared build. -/
private def runUsage :=
  "Usage: lake run kernel-conformance [--build-id ID] [--fresh-seed] \
    [--replay INPUT]"

/-- Shared mutation corpus restored across runs and by the Actions cache. -/
private def sharedCorpusDir (root : FilePath) : FilePath :=
  root / ".lake/conformance/corpus"

/-- Flush progress immediately, including when output is redirected to a file. -/
private def announce (message : String) : IO Unit := do
  let stdout ← IO.getStdout
  stdout.putStrLn message
  stdout.flush

/-- Load and range-check the bounded libFuzzer campaign parameters. -/
private def campaign : IO (Array (String × Nat)) := do
  let path := "Fuzz/campaign.toml"
  let .ok table ← (Toml.loadToml (Parser.mkInputContext (← IO.FS.readFile path) path)).toBaseIO
    | throw <| IO.userError "Invalid campaign TOML"
  #[(`seed, 1, 2147483647), (`runs, 1, 10000000), (`max_len, 1, 33554432),
    (`timeout, 1, 300), (`rss_limit_mb, 1, 16384)].mapM fun (key, low, high) => do
      let some (.integer _ value) := table.find? key
        | throw <| IO.userError s!"Missing campaign integer: {key}"
      unless value >= low && value <= high do
        throw <| IO.userError s!"Campaign {key} must be between {low} and {high}"
      return (key.toString, value.toNat)

/-- List a directory's input paths in deterministic order. -/
private def files (directory : FilePath) : IO (Array String) := do
  let entries ← directory.readDir
  return (entries.map fun entry => entry.path.toString).qsort (· < ·)

/-- Regular files in a directory, in deterministic path order. -/
private def regularFiles (directory : FilePath) : IO (Array FilePath) := do
  unless ← directory.pathExists do return #[]
  let entries ← directory.readDir
  let mut out : Array FilePath := #[]
  for entry in entries do
    unless ← entry.path.isDir do
      out := out.push entry.path
  return out.qsort (fun a b => a.toString < b.toString)

/-- Base name of a regular file, which a directory entry always has. -/
private def baseName (path : FilePath) : IO String := do
  let some name := path.fileName
    | throw <| IO.userError s!"Corpus file has no name: {path}"
  return name

/-- Copy each regular file into `destination`, preserving base names. -/
private def copyCorpusFiles (source destination : FilePath) : IO Nat := do
  IO.FS.createDirAll destination
  let paths ← regularFiles source
  for path in paths do
    copyFile path (destination / (← baseName path))
  return paths.size

/-- Hash every regular file so a later corpus edit cannot rewrite this run. -/
private def corpusIdentity (logs : FilePath) (directory : FilePath) : IO Json := do
  let paths ← regularFiles directory
  let mut total : Nat := 0
  let mut named : Array (String × Json) := #[]
  for path in paths do
    let bytes ← IO.FS.readBinFile path
    total := total + bytes.size
    let name ← baseName path
    let hash ← digest logs s!"corpus-{name}" path
    named := named.push (name, toJson hash)
  return Json.mkObj [
    ("fileCount", toJson paths.size),
    ("totalBytes", toJson total),
    ("files", Json.mkObj named.toList)]

/-- Campaign integer named `key`, or `fallback` when the table omitted it. -/
private def campaignNat (limits : Array (String × Nat)) (key : String)
    (fallback : Nat) : Nat :=
  (limits.find? (·.1 == key)).map (·.2) |>.getD fallback

/-- Cap on promoted corpus files after merge. -/
private def maxSharedCorpusFiles : Nat := 256

/-- Cap on promoted corpus bytes after merge. -/
private def maxSharedCorpusBytes : Nat := 1048576

/-- Read libFuzzer's executed-unit count from its final statistics. -/
private def executedCount (output : String) : Option Nat := do
  let line ← (output.splitOn "\n").find? (·.startsWith "stat::number_of_executed_units:")
  let value ← (line.splitOn ":").getLast?
  value.trimAscii.toString.toNat?

/-- Require an injected disagreement to fail and preserve its reproduction artifacts. -/
private def requireMismatch (output : IO.Process.Output) (directory : FilePath)
    (expected : ByteArray) : IO Unit := do
  unless output.exitCode != 0 &&
      output.stderr.contains "injected mismatch: verified check verdict" &&
      output.stderr.contains "conformance mismatch: check verdict" do
    throw <| IO.userError "Negative control did not fail for the injected disagreement"
  unless (← IO.FS.readBinFile (directory / "mismatch.input")) == expected do
    throw <| IO.userError "Negative control did not preserve the complete input"
  for name in #["core.txt", "core.bytes", "verified.txt", "verified.bytes"] do
    unless ← (directory / name).pathExists do
      throw <| IO.userError s!"Negative control omitted {name}"

/-- Durable evidence locations and in-memory report state for one invocation. -/
private structure RunContext where
  /-- Canonical repository root used to resolve build artifacts. -/
  root : FilePath
  /-- Prepared binary snapshot used or produced by this invocation. -/
  buildId : String
  /-- Run directory relative to the root, used in portable replay commands. -/
  relativeDirectory : FilePath
  /-- Absolute directory containing this invocation's durable evidence. -/
  directory : FilePath
  /-- Directory containing subprocess invocations and output. -/
  logs : FilePath
  /-- Directory containing mismatch reproduction artifacts. -/
  failures : FilePath
  /-- Evidence fields accumulated before each report snapshot. -/
  report : IO.Ref (List (String × Json))
  /-- Human-readable stage to identify where an unsuccessful run stopped. -/
  stage : IO.Ref String

namespace RunContext

/-- Allocate a new build snapshot, or a run using the given prepared build. -/
private def create (prepared : Option String := none) : IO RunContext := do
  let root ← IO.FS.realPath "."
  let id := s!"{← IO.monoNanosNow}"
  let buildId := prepared.getD id
  let parent := if prepared.isSome then "runs" else "prepared"
  let relativeDirectory := FilePath.mk ".lake/conformance" / parent / id
  let directory := root / relativeDirectory
  let logs := directory / "logs"
  let failures := directory / "failures"
  IO.FS.createDirAll logs
  IO.FS.createDirAll failures
  let report ← IO.mkRef [("buildId", toJson buildId)]
  let stage ← IO.mkRef "Preparing run details"
  return { root, buildId, relativeDirectory, directory, logs, failures, report, stage }

/-- Announce a meaningful stage and retain its name for failure diagnostics. -/
private def beginStage (context : RunContext) (description : String) : IO Unit := do
  context.stage.set description
  announce s!"\n{description}..."

/-- Add one evidence field to the eventual run report. -/
private def record (context : RunContext) (key : String) (value : Json) : IO Unit :=
  context.report.modify ((key, value) :: ·)

/-- Persist the current evidence with the run's lifecycle status. -/
private def save (context : RunContext) (status : String) : IO Unit := do
  IO.FS.writeFile (context.directory / "report.json") <|
    (Json.mkObj (("status", toJson status) :: (← context.report.get))).pretty

/-- Record the archived input and exact command needed to replay it. -/
private def recordReplay (context : RunContext) (relative : FilePath) : IO Unit := do
  let input := context.relativeDirectory / relative
  let command := s!"nix develop -c lake run kernel-conformance \
    --build-id {context.buildId} --replay " ++
    (toJson input.toString).compress
  context.record "replayInput" (toJson relative.toString)
  context.record "replayCommand" (toJson command)

/-- Preserve failure evidence, emit the error, and return a failing exit code. -/
private def fail (context : RunContext) (error : IO.Error) : IO UInt32 := do
  if ← (context.failures / "mismatch.input").pathExists then
    context.recordReplay (FilePath.mk "failures" / "mismatch.input")
  context.record "error" (toJson error.toString)
  let stage ← context.stage.get
  context.record "failedStage" (toJson stage)
  context.save "failed"
  let stderr ← IO.getStderr
  stderr.putStrLn s!"\nFAIL during: {stage}\n{error}"
  if let some (_, command) := (← context.report.get).find? (·.1 == "replayCommand") then
    if let .ok command := command.getStr? then stderr.putStrLn s!"Replay: {command}"
  stderr.flush
  return 1

end RunContext

/-- Paths to the two providers and their shared conformance driver. -/
private structure Harness where
  /-- Instrumented Bitcoin Core bitcoinkernel library. -/
  core : FilePath
  /-- Instrumented btc-verified bitcoinkernel library. -/
  verified : FilePath
  /-- libFuzzer driver that compares both libraries. -/
  binary : FilePath

/-- Stable filenames within an independently reusable prepared build. -/
private def preparedHarness (directory : FilePath) : Harness :=
  let extension := if Platform.isOSX then "dylib" else "so"
  { core := directory / s!"libbitcoinkernel.{extension}"
    verified := directory / s!"libbtc_verified_kernel.{extension}"
    binary := directory / "transaction" }

/-- All executables and providers whose identities define a prepared build. -/
private def artifacts (directory : FilePath) : Array (String × FilePath) :=
  let harness := preparedHarness directory
  #[("core", harness.core), ("verified", harness.verified), ("driver", harness.binary),
    ("harness", directory / "kernel-conformance-harness")]

/-- Decode structured build evidence with an actionable error on invalid data. -/
private def readJson (path : FilePath) : IO Json := do
  unless ← path.pathExists do
    throw <| IO.userError s!"Missing {path}. Run: {buildCommand}"
  let .ok value := Json.parse (← IO.FS.readFile path)
    | throw <| IO.userError s!"Invalid JSON in {path}. Run: {buildCommand}"
  return value

/-- Read a required typed manifest field without silently inventing a default. -/
private def manifestField [FromJson α] (manifest : Json) (key : String) : IO α := do
  let decoded : Except String α := do fromJson? (← manifest.getObjVal? key)
  let .ok value := decoded
    | throw <| IO.userError s!"Invalid prepared-build field: {key}. Run: {buildCommand}"
  return value

/-- Parse `--fresh-seed` and `--replay INPUT` from remaining arguments. -/
private def parseRunFlags (args : List String) : IO (Bool × Option FilePath) := do
  let mut rest := args
  let mut fresh := false
  let mut replay : Option FilePath := none
  while !rest.isEmpty do
    match rest with
    | "--fresh-seed" :: more =>
      if fresh then throw <| IO.userError runUsage
      fresh := true
      rest := more
    | "--replay" :: path :: more =>
      unless replay.isNone do throw <| IO.userError runUsage
      replay := some (← IO.FS.realPath path)
      rest := more
    | "--replay" :: [] => throw <| IO.userError runUsage
    | _ => throw <| IO.userError runUsage
  return (fresh, replay)

/-- True when `BTC_VERIFIED_FRESH_SEED` is 1, true, or yes. -/
private def envFreshSeed : IO Bool := do
  match (← IO.getEnv "BTC_VERIFIED_FRESH_SEED") with
  | none => return false
  | some value =>
    let normalized := value.trimAscii.toString.toLower
    return normalized == "1" || normalized == "true" || normalized == "yes"

/-- Resolve build selection, fresh-seed, and an optional single-input replay. -/
private def runArguments (args : List String) :
    IO (String × Bool × Option FilePath) := do
  let (buildId, rest) ← match args with
    | "--build-id" :: id :: rest => pure (id, rest)
    | _ => do
      let current := FilePath.mk ".lake/conformance/prepared/current"
      unless ← current.pathExists do
        throw <| IO.userError s!"No prepared conformance build. Run: {buildCommand}"
      pure ((← IO.FS.readFile current).trimAscii.toString, args)
  unless buildId.toNat?.isSome do throw <| IO.userError "Invalid conformance build ID"
  let (cliFresh, replay) ← parseRunFlags rest
  return (buildId, cliFresh || (← envFreshSeed), replay)

/-- Record source state with distinct names for build inputs and the run workspace. -/
private def recordWorkspace (context : RunContext) (fieldPrefix : String) : IO Unit := do
  context.record s!"{fieldPrefix}revision"
    (toJson (← checked context.logs "revision" "git" #["rev-parse", "HEAD"]))
  let dirty ← checked context.logs "status" "git" #["status", "--porcelain"]
  context.record s!"{fieldPrefix}localChanges" (toJson dirty)
  context.record s!"{fieldPrefix}cleanWorktree" (toJson dirty.isEmpty)
  -- A patch aids review, but untracked files and dirty dependency trees are
  -- not reconstructed. Reproduction also requires the pinned clean dependencies.
  discard <| checked context.logs "local-diff" "git" #["diff", "HEAD", "--binary"]

/-- Record source and tool identities while preparing the binaries they describe. -/
private def recordBuildMetadata (context : RunContext) : IO Unit := do
  recordWorkspace context ""
  context.record "sourceRoot" (toJson context.root.toString)
  context.record "coreRevision" (toJson (← coreRevision))
  context.record "leanVersion"
    (toJson (← checked context.logs "lean-version" "lean" #["--version"]))
  context.record "lakeVersion"
    (toJson (← checked context.logs "lake-version" "lake" #["--version"]))
  context.record "instrumentation" (toJson "libFuzzer coverage: Core, btc-verified generated \
    Lean C, C boundary, and driver; dependencies and Lean runtime are uninstrumented; \
    no address/leak analysis")

/-- Read runtime campaign bounds independently of the saved binary build provenance. -/
private def recordRunMetadata (context : RunContext) : IO (Array (String × Nat)) := do
  recordWorkspace context "runWorkspace."
  let limits ← campaign
  context.record "campaign" (Json.mkObj (limits.toList.map fun (key, value) => (key, toJson value)))
  return limits

/-- Require one object or library to reference SanitizerCoverage callbacks. -/
private def requireCoverage (logs : FilePath) (label description : String)
    (object : FilePath) : IO Unit := do
  let symbols ← checked logs label "nm" #["-u", object.toString]
  unless symbols.contains "__sanitizer_cov_" do
    throw <| IO.userError s!"{description} lacks SanitizerCoverage callbacks"

/-- Build btc-verified separately so coverage flags never contaminate ordinary Lake objects. -/
private def buildVerified (context : RunContext) (cc : String) : IO FilePath := do
  context.record "coverageCompilerVersion" (toJson
    (← checked context.logs "coverage-compiler-version" cc #["--version"]))
  let ccHash ← digest context.logs "coverage-compiler-hash" (FilePath.mk cc)
  -- A distinct config filename gives coverage builds their own Lake config
  -- cache as well as their own object directory.
  let coverageLakefile := context.root / ".lake/conformance/lakefile.coverage.lean"
  IO.FS.writeFile coverageLakefile (← IO.FS.readFile (context.root / "lakefile.lean"))
  discard <| checked context.logs "verified-build" "lake"
    #["-R", "-f", coverageLakefile.toString, "-K", "transactionCoverage=true",
      "-K", s!"transactionCoverageCompiler={ccHash}", "build", "kernel"]
    #[ ("CC", some cc), ("LEAN_CC", some cc) ]
  let verified := context.root / ".lake/conformance/verified-build/lib" /
    s!"libbtc_verified_kernel.{if Platform.isOSX then "dylib" else "so"}"
  for (label, object) in #[
      ("verified-kernel-coverage", context.root /
        ".lake/conformance/verified-build/ir/Kernel/Transaction.c.o.export"),
      ("verified-model-coverage", context.root /
        ".lake/conformance/verified-build/ir/BtcVerified/Packed/Codec.c.o.export"),
      ("verified-boundary-coverage", context.root /
        ".lake/conformance/verified-build/kernel/bitcoinkernel.o")] do
    requireCoverage context.logs label label object
  requireCoverage context.logs "verified-coverage-symbols" "Verified kernel" verified
  return verified

/-- Compile the coverage-guided driver that loads and compares both providers. -/
private def buildDriver (context : RunContext) (cc : String) : IO FilePath := do
  let binary := context.directory / "transaction"
  let linker := if Platform.isOSX then #[] else #["-ldl", "-rdynamic"]
  discard <| checked context.logs "driver-build" cc
    (#["-std=c11", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-fsanitize=fuzzer",
      "-I", ".lake/build/kernel/include", "Fuzz/transaction.c"] ++ linker ++
      #["-o", binary.toString])
  return binary

/-- Build both providers and the one coverage-guided driver that compares them. -/
private def buildHarness (context : RunContext) : IO Harness := do
  let snapshot := preparedHarness context.directory
  context.beginStage "Building pinned Bitcoin Core \
    (reuses a matching build; first build can take minutes)"
  let core ← buildCore context.logs
  copyFile core snapshot.core
  announce "  Bitcoin Core ready."
  context.beginStage "Building btc-verified and checking coverage instrumentation"
  let cc ← compiler context.logs "FUZZ_CC" "clang"
  let verified ← buildVerified context cc
  copyFile verified snapshot.verified
  announce "  btc-verified ready; coverage instrumentation checked."
  context.beginStage "Building the comparison driver"
  discard <| buildDriver context cc
  announce "  Comparison driver ready."
  return snapshot

/-- Save complete build provenance and atomically select the successful snapshot. -/
private def prepare (context : RunContext) : IO Unit := do
  context.beginStage "Recording build source and toolchain details"
  recordBuildMetadata context
  context.save "building"
  discard <| buildHarness context
  context.beginStage "Saving reusable conformance binaries"
  let harness := context.directory / "kernel-conformance-harness"
  copyFile (← IO.appPath) harness
  IO.setAccessRights harness {
    user := {read := true, write := true, execution := true}
    group := {read := true, execution := true}
    other := {read := true, execution := true} }
  let hashes ← (artifacts context.directory).mapM fun (name, path) => do
    let hash ← digest context.logs s!"{name}-hash" path
    context.record s!"{name}Sha256" (toJson hash)
    return (name, toJson hash)
  context.record "coreBuildIdentity" (← readJson (context.logs / "core-build-identity.json"))
  let manifest := Json.mkObj [
    ("schemaVersion", toJson (1 : Nat)), ("buildId", toJson context.buildId),
    ("artifacts", Json.mkObj hashes.toList),
    ("provenance", Json.mkObj (← context.report.get))]
  context.save "built"
  IO.FS.writeFile (context.directory / "manifest.json") manifest.pretty
  let parent := context.root / ".lake/conformance/prepared"
  let pending := parent / s!"current-{context.buildId}.tmp"
  IO.FS.writeFile pending (context.buildId ++ "\n")
  IO.FS.rename pending (parent / "current")
  announce s!"\nBUILD READY: {context.buildId}"
  announce "Run a campaign: nix develop -c lake run kernel-conformance"

/-- Validate and record a saved binary snapshot without rebuilding any component. -/
private def loadPrepared (context : RunContext) : IO Harness := do
  context.beginStage s!"Loading prepared build {context.buildId} (no compilation)"
  let relative := FilePath.mk ".lake/conformance/prepared" / context.buildId
  let directory := context.root / relative
  let manifest ← readJson (directory / "manifest.json")
  let version : Nat ← manifestField manifest "schemaVersion"
  let id : String ← manifestField manifest "buildId"
  unless version == 1 && id == context.buildId do
    throw <| IO.userError s!"Prepared-build identity or format mismatch. Run: {buildCommand}"
  let provenance : Json ← manifestField manifest "provenance"
  for field in #["revision", "coreRevision", "leanVersion", "lakeVersion",
      "coverageCompilerVersion", "sourceRoot", "instrumentation", "localChanges"] do
    discard <| (manifestField provenance field : IO String)
  discard <| (manifestField provenance "cleanWorktree" : IO Bool)
  let recordedId : String ← manifestField provenance "buildId"
  let coreIdentity : Json ← manifestField provenance "coreBuildIdentity"
  unless recordedId == id && coreIdentity.getObj?.isOk do
    throw <| IO.userError s!"Invalid prepared-build provenance. Run: {buildCommand}"
  let hashes : Json ← manifestField manifest "artifacts"
  for (name, path) in artifacts directory do
    unless ← path.pathExists do
      throw <| IO.userError s!"Missing prepared {name}: {path}. Run: {buildCommand}"
    let expected : String ← manifestField hashes name
    let recorded : String ← manifestField provenance s!"{name}Sha256"
    unless expected == recorded do
      throw <| IO.userError s!"Conflicting prepared {name} identities. Run: {buildCommand}"
    unless (← digest context.logs s!"{name}-hash" path) == expected do
      throw <| IO.userError s!"Prepared {name} changed since it was built. Run: {buildCommand}"
  let currentHarness ← IO.FS.realPath (← IO.appPath)
  unless currentHarness == (← IO.FS.realPath (directory / "kernel-conformance-harness")) do
    let expected : String ← manifestField hashes "harness"
    unless (← digest context.logs "active-harness-hash" currentHarness) == expected do
      throw <| IO.userError "This harness does not match the selected build. \
        Use: nix develop -c lake run kernel-conformance"
  context.record "buildDirectory" (toJson relative.toString)
  context.record "build" manifest
  IO.FS.writeFile (context.directory / "build-manifest.json") manifest.pretty
  announce "  Prepared binaries verified."
  return preparedHarness directory

/-- Translate campaign limits into libFuzzer mutation flags. -/
private def mutationFlags (limits : Array (String × Nat)) : Array String :=
  limits.map fun (key, value) => s!"-{key}={value}"

/-- Derive single-execution flags that preserve complete replay inputs. -/
private def replayFlags (limits : Array (String × Nat)) : Array String :=
  -- File mode repeats EACH file and truncates it to max_len. Replay exactly
  -- once, without truncation; retain the timeout/RSS bounds for large inputs.
  (limits.filter fun p => p.1 != "runs" && p.1 != "max_len").map
    (fun (key, value) => s!"-{key}={value}") |>.append #["-runs=1", "-max_len=0"]

/-- libFuzzer flags that precede corpus and input paths, including extra
campaign, replay, or merge options. -/
private def fuzzerFlags (artifactPrefix : FilePath) (extra : Array String := #[]) :
    Array String :=
  #["-print_final_stats=1", s!"-artifact_prefix={artifactPrefix}/"] ++ extra

/-- Driver flags after `-ignore_remaining_args=1`, with `--inject-mismatch` only
when requested. -/
private def driverFlags (harness : Harness) (artifacts : FilePath)
    (injectMismatch := false) : Array String :=
  #[s!"--core={harness.core}", s!"--verified={harness.verified}",
    s!"--artifacts={artifacts}"] ++
    if injectMismatch then #["--inject-mismatch"] else #[]

/-- libFuzzer flags and corpus or input paths, then `-ignore_remaining_args=1`,
then driver flags. -/
private def harnessArguments (fuzzerFlags inputs driverFlags : Array String) :
    Array String :=
  fuzzerFlags ++ inputs ++ #["-ignore_remaining_args=1"] ++ driverFlags

/-- Re-run one archived input without mutation or the campaign's size cap. -/
private def replaySavedInput (context : RunContext) (harness : Harness)
    (limits : Array (String × Nat)) (input : FilePath) : IO Unit := do
  context.beginStage s!"Replaying saved input: {input}"
  let archived := context.directory / "replay.input"
  IO.FS.writeBinFile archived (← IO.FS.readBinFile input)
  context.recordReplay "replay.input"
  discard <| checked context.logs "replay" harness.binary.toString
    (harnessArguments (fuzzerFlags context.failures (replayFlags limits))
      #[archived.toString] (driverFlags harness context.failures))

/-- Replay small transaction fixtures and large size boundaries before mutation. -/
private def replayRegressions (context : RunContext) (harness : Harness)
    (limits : Array (String × Nat)) (seeds : FilePath) : IO Nat := do
  let small ← files seeds
  let large ← files (context.directory / "large")
  context.beginStage s!"Replaying {small.size} transaction fixtures \
    and {large.size} size-boundary inputs"
  let extra := replayFlags limits
  let fuzzer := fuzzerFlags context.failures extra
  let driver := driverFlags harness context.failures
  discard <| checked context.logs "small-replay" harness.binary.toString
    (harnessArguments fuzzer small driver)
  discard <| checked context.logs "large-replay" harness.binary.toString
    (harnessArguments fuzzer large driver)
  let count := small.size + large.size
  context.record "regressionInputs" (toJson count)
  announce s!"  Passed: both implementations agreed on all {count} regression inputs."
  return count

/-- Show the first and final counters, and at most one intermediate update per second. -/
private def liveProgress (target : Nat) : IO (String → IO Unit) := do
  let lastUpdate ← IO.mkRef (none : Option Nat)
  return fun line => do
    let some message := formatProgress target line | pure ()
    let now ← IO.monoMsNow
    let previous ← lastUpdate.get
    if previous.isNone || now - previous.getD 0 >= 1000 || line.contains "DONE" then
      announce s!"  {message}"
      lastUpdate.set (some now)

/-- Mutate the campaign corpus and require feedback from the driver and both
providers. -/
private def runMutationCampaign (context : RunContext) (harness : Harness)
    (limits : Array (String × Nat)) (seeds corpus : FilePath) : IO Nat := do
  let target := (limits.find? (·.1 == "runs")).map (·.2) |>.getD 0
  let seed := (limits.find? (·.1 == "seed")).map (·.2) |>.getD 0
  let maxLength := (limits.find? (·.1 == "max_len")).map (·.2) |>.getD 0
  context.beginStage s!"Fuzzing {target} executions (seed {seed}, input limit {maxLength} bytes)"
  announce "  Coverage counts reached blocks/edges and features, not a percentage."
  announce "  Corpus is the retained set of useful inputs; executions can repeat inputs."
  let progress ← liveProgress target
  let fuzz ← run context.logs "campaign" harness.binary.toString
    (harnessArguments (fuzzerFlags context.failures (mutationFlags limits))
      #[corpus.toString, seeds.toString] (driverFlags harness context.failures))
    (onStderrLine := some progress)
  let count := executedCount fuzz.stderr
  context.record "executedUnits" (toJson count)
  unless fuzz.exitCode == 0 && count == (limits.find? (·.1 == "runs")).map (·.2) &&
      fuzz.stderr.contains "INFO: Loaded 3 modules" &&
      fuzz.stderr.contains "INFO: Loaded 3 PC tables" do
    throw <| IO.userError s!"Campaign failed or execution count missing; \
      coverage modules may also be unregistered; see {context.logs / "campaign.log"}"
  for statistic in formatFinalStats fuzz.stderr do announce s!"  {statistic}"
  return count.getD 0

/-- Verify the harness notices, preserves, and reproduces an injected disagreement. -/
private def verifyMismatchDetector (context : RunContext) (harness : Harness)
    (limits : Array (String × Nat)) (seeds : FilePath) : IO Unit := do
  context.beginStage "Testing the mismatch detector (intentional failures are expected)"
  let fixture ← IO.FS.readBinFile (seeds / "legacy-payment")
  let negative := context.directory / "negative"
  let reproduced := context.directory / "negative-replay"
  IO.FS.createDirAll negative
  IO.FS.createDirAll reproduced
  let replay := replayFlags limits
  let injected := harnessArguments (fuzzerFlags negative replay)
    #[(seeds / "legacy-payment").toString]
    (driverFlags harness negative (injectMismatch := true))
  requireMismatch (← run context.logs "negative" harness.binary.toString injected)
    negative fixture
  let saved := negative / "mismatch.input"
  discard <| checked context.logs "negative-clean-replay" harness.binary.toString
    (harnessArguments (fuzzerFlags context.failures replay)
      #[saved.toString] (driverFlags harness context.failures))
  requireMismatch (← run context.logs "negative-injected-replay" harness.binary.toString
    (harnessArguments (fuzzerFlags reproduced replay)
      #[saved.toString]
      (driverFlags harness reproduced (injectMismatch := true)))) reproduced fixture
  context.record "negativeControl" (toJson "baseline agreed; injected mismatch saved; \
    clean and injected replay verified")
  announce "  Passed: an intentional disagreement was caught, saved, and reproduced; \
    clean replay agreed."

/-- Restore the shared corpus into this run, or start empty. -/
private def restoreSharedCorpus (context : RunContext) (freshSeed : Bool) :
    IO (FilePath × FilePath) := do
  let shared := sharedCorpusDir context.root
  let corpus := context.directory / "corpus"
  let snapshot := context.directory / "corpus-restored"
  IO.FS.createDirAll corpus
  IO.FS.createDirAll snapshot
  let mut mode := "fresh-seed"
  if !freshSeed then
    let restored ← copyCorpusFiles shared snapshot
    discard <| copyCorpusFiles snapshot corpus
    mode := if restored > 0 then "restored" else "fresh-seed-fallback"
  context.record "freshSeed" (toJson freshSeed)
  context.record "corpusMode" (toJson mode)
  context.record "sharedCorpus" (toJson shared.toString)
  match (← IO.getEnv "BTC_VERIFIED_CORPUS_CACHE_HIT") with
  | some value => context.record "corpusCacheHit" (toJson value)
  | none => pure ()
  let identity ← corpusIdentity context.logs snapshot
  context.record "corpusRestored" identity
  IO.FS.writeFile (context.directory / "corpus-restored.json") identity.pretty
  announce s!"  Mutation corpus: {mode}."
  return (shared, corpus)

/-- Replay restored corpus files so a prior discovery is exercised before
mutation. -/
private def replayRestoredCorpus (context : RunContext) (harness : Harness)
    (limits : Array (String × Nat)) (snapshot : FilePath) : IO Nat := do
  let restored ← files snapshot
  if restored.isEmpty then return 0
  context.beginStage s!"Replaying {restored.size} restored corpus inputs"
  discard <| checked context.logs "corpus-replay" harness.binary.toString
    (harnessArguments (fuzzerFlags context.failures (replayFlags limits))
      restored (driverFlags harness context.failures))
  context.record "restoredCorpusReplay" (toJson restored.size)
  announce s!"  Passed: both implementations agreed on all {restored.size} \
    restored corpus inputs."
  return restored.size

/-- Keep the path-sorted prefix of regular files in `directory` that fits
both shared-corpus caps, and delete the remaining files. Returns the kept
file count and total bytes. -/
private def enforceSharedCorpusCaps (directory : FilePath) :
    IO (Nat × Nat) := do
  unless ← directory.pathExists do return (0, 0)
  let paths ← regularFiles directory
  let mut kept : Nat := 0
  let mut total : Nat := 0
  let mut dropping : Bool := false
  for path in paths do
    if dropping then
      IO.FS.removeFile path
    else
      let size := (← IO.FS.readBinFile path).size
      if kept < maxSharedCorpusFiles &&
          total + size <= maxSharedCorpusBytes then
        kept := kept + 1
        total := total + size
      else
        dropping := true
        IO.FS.removeFile path
  return (kept, total)

/-- Record promoted shared-corpus file count, byte total, and both caps. -/
private def recordSharedCorpusSize (context : RunContext)
    (fileCount totalBytes : Nat) : IO Unit := do
  context.record "sharedCorpusFileCount" (toJson fileCount)
  context.record "sharedCorpusBytes" (toJson totalBytes)
  context.record "sharedCorpusBounded"
    (toJson (fileCount <= maxSharedCorpusFiles &&
      totalBytes <= maxSharedCorpusBytes))

/-- Merge this run's retained units into the shared corpus with the current
harness, then keep a path-sorted prefix within both size caps. -/
private def persistSharedCorpus (context : RunContext) (harness : Harness)
    (limits : Array (String × Nat)) (shared runCorpus : FilePath) :
    IO Unit := do
  context.beginStage "Merging useful discoveries into the shared corpus"
  IO.FS.createDirAll shared
  let mergeDir := context.directory / "corpus-merge"
  if ← mergeDir.pathExists then IO.FS.removeDirAll mergeDir
  IO.FS.createDirAll mergeDir
  let runFiles ← regularFiles runCorpus
  let sharedFiles ← regularFiles shared
  if runFiles.isEmpty && sharedFiles.isEmpty then
    let (fileCount, totalBytes) ← enforceSharedCorpusCaps shared
    context.record "corpusPromoted" (toJson false)
    recordSharedCorpusSize context fileCount totalBytes
    return ()
  let mut sources : Array String := #[]
  if !runFiles.isEmpty then sources := sources.push runCorpus.toString
  if !sharedFiles.isEmpty then sources := sources.push shared.toString
  let timeout := campaignNat limits "timeout" 10
  let rss := campaignNat limits "rss_limit_mb" 2048
  let maxLen := campaignNat limits "max_len" 4096
  discard <| checked context.logs "corpus-merge" harness.binary.toString
    (harnessArguments
      (fuzzerFlags context.failures
        #["-merge=1", s!"-timeout={timeout}", s!"-rss_limit_mb={rss}",
          s!"-max_len={maxLen}"])
      (#[mergeDir.toString] ++ sources)
      (driverFlags harness context.failures))
  let previous := FilePath.mk (shared.toString ++ ".prev")
  if ← previous.pathExists then IO.FS.removeDirAll previous
  if ← shared.pathExists then IO.FS.rename shared previous
  IO.FS.rename mergeDir shared
  if ← previous.pathExists then IO.FS.removeDirAll previous
  let (fileCount, totalBytes) ← enforceSharedCorpusCaps shared
  let identity ← corpusIdentity context.logs shared
  context.record "corpusPromoted" (toJson true)
  context.record "sharedCorpusAfter" identity
  recordSharedCorpusSize context fileCount totalBytes
  IO.FS.writeFile (context.directory / "corpus-shared.json") identity.pretty
  announce s!"  Shared corpus now has {fileCount} minimized inputs \
    ({totalBytes} bytes)."

/-- Run deterministic regressions, bounded mutation, and the detector control. -/
private def runCampaign (context : RunContext) (harness : Harness)
    (limits : Array (String × Nat)) (freshSeed : Bool) : IO String := do
  context.beginStage (if freshSeed
    then "Preparing transaction fixtures and a fresh corpus"
    else "Preparing transaction fixtures and the shared mutation corpus")
  generateSeeds context.directory
  let seeds := context.directory / "seeds"
  let (shared, corpus) ← restoreSharedCorpus context freshSeed
  let snapshot := context.directory / "corpus-restored"
  let regressions ← replayRegressions context harness limits seeds
  let restored ← replayRestoredCorpus context harness limits snapshot
  let executions ← runMutationCampaign context harness limits seeds corpus
  verifyMismatchDetector context harness limits seeds
  if freshSeed then
    context.record "corpusPromoted" (toJson false)
    announce "  Fresh seed: did not write the shared corpus directory."
  else
    persistSharedCorpus context harness limits shared corpus
  return s!"No differences found in {executions} fuzz executions, \
    {regressions} regression inputs, and {restored} restored corpus inputs.\n\
    Mismatch detector checks passed."

/-- Execute the requested campaign or replay with durable status updates. -/
private def execute (context : RunContext) (replay : Option FilePath)
    (freshSeed : Bool) : IO Unit := do
  context.save "loading"
  let harness ← loadPrepared context
  context.beginStage "Preparing run details"
  let limits ← recordRunMetadata context
  context.save "running"
  let summary ← match replay with
    | some input => do
      replaySavedInput context harness limits input
      pure "Both implementations agreed on the saved input."
    | none => runCampaign context harness limits freshSeed
  context.save "passed"
  announce s!"\nPASS: {summary}"

/-- Prepare reusable binaries, or run a campaign or replay against a saved build. -/
def main (args : List String) : IO UInt32 := do
  if args == ["--build-only"] then
    let context ← RunContext.create
    announce "Preparing kernel conformance"
    announce s!"Logs: {context.logs}"
    let result ← try
      prepare context
      pure 0
    catch error => context.fail error
    announce s!"Report: {context.directory / "report.json"}"
    return result
  let (buildId, freshSeed, replay) ← runArguments args
  let context ← RunContext.create (some buildId)
  announce "Kernel conformance: btc-verified vs Bitcoin Core"
  announce s!"Logs: {context.logs}"
  let result ← try
    execute context replay freshSeed
    pure 0
  catch error => context.fail error
  announce s!"Report: {context.directory / "report.json"}"
  return result
