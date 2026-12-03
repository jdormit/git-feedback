import { copyFileSync, existsSync, mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { isAbsolute, join, resolve } from "node:path"
import { emptyTree, git, gitTry, resolveCommitish, resolveObject } from "./git"

export interface ParsedSpec {
  revs: string[]
  paths: string[]
  cached: boolean
  mergeBase: boolean
}

export interface Resolved {
  base: string
  head: string
}

function isRevArg(cwd: string, arg: string): boolean {
  const range = /^(.*?)(\.\.\.?)(.*)$/.exec(arg)
  if (range) {
    const sides = [range[1], range[3]].filter((s): s is string => !!s)
    return sides.length > 0 && sides.every((s) => resolveObject(cwd, s) !== null)
  }
  if (arg.endsWith("^!")) return resolveObject(cwd, arg.slice(0, -2)) !== null
  return resolveObject(cwd, arg) !== null
}

function isMagicPathspec(arg: string): boolean {
  return arg.startsWith(":")
}

function looksLikePathspec(arg: string): boolean {
  return isMagicPathspec(arg) || /[*?[\\]/.test(arg)
}

function isTracked(cwd: string, arg: string): boolean {
  return (
    gitTry(["ls-files", "--error-unmatch", "--", arg], { cwd }) !== null ||
    !!gitTry(["ls-tree", "--name-only", "HEAD", "--", arg], { cwd })?.trim()
  )
}

/**
 * Like git, an argument before `--` must be a revision or a path. Unlike git,
 * a tracked path that was deleted still counts, so deleting a file under
 * review doesn't make the review unrefreshable.
 */
function checkPathArg(cwd: string, arg: string, hasDashDash: boolean): void {
  if (hasDashDash) throw new Error(`bad revision '${arg}'`)
  if (existsSync(resolve(cwd, arg)) || looksLikePathspec(arg) || isTracked(cwd, arg)) return
  throw new Error(
    `ambiguous argument '${arg}': unknown revision or path not in the working tree. Use '--' to separate paths from revisions`,
  )
}

type ArgKind = "option" | "rev" | "path"

function classify(spec: string[], cwd: string): { parsed: ParsedSpec; kinds: ArgKind[] } {
  const parsed: ParsedSpec = { revs: [], paths: [], cached: false, mergeBase: false }
  const hasDashDash = spec.includes("--")
  const kinds: ArgKind[] = []
  let afterDashDash = false
  for (const arg of spec) {
    let kind: ArgKind = "option"
    if (afterDashDash) kind = "path"
    else if (arg === "--") afterDashDash = true
    else if (arg === "--cached" || arg === "--staged") parsed.cached = true
    else if (arg === "--merge-base") parsed.mergeBase = true
    else if (arg === "--no-index") throw new Error("--no-index diffs are not supported")
    else if (arg.startsWith("-")) {
      // Other git diff options don't change what is compared.
    } else if (parsed.paths.length === 0 && isRevArg(cwd, arg)) kind = "rev"
    else {
      checkPathArg(cwd, arg, hasDashDash)
      kind = "path"
    }
    if (kind === "rev") parsed.revs.push(arg)
    if (kind === "path") parsed.paths.push(arg)
    kinds.push(kind)
  }
  if (parsed.revs.length > 2) throw new Error("Combined diffs of more than two revisions are not supported")
  return { parsed, kinds }
}

/** Split `git diff` arguments into the parts that decide what is compared. */
export function parseSpec(spec: string[], cwd: string): ParsedSpec {
  return classify(spec, cwd).parsed
}

function prefixPathspec(prefix: string, arg: string): string {
  if (isAbsolute(arg)) return arg
  if (!isMagicPathspec(arg)) return join(prefix, arg)
  const long = /^:\(([^)]*)\)(.*)$/.exec(arg)
  if (long) {
    const [, magic = "", pattern = ""] = long
    return magic.split(",").includes("top") ? arg : `:(${magic})${join(prefix, pattern)}`
  }
  const [, magic = "", pattern = ""] = /^:([!^/]*):?(.*)$/.exec(arg) ?? []
  return magic.includes("/") ? arg : `:${magic}${join(prefix, pattern)}`
}

/**
 * Check SPEC as given in directory CWD and rewrite it the way reviews store
 * it: paths relative to the worktree root, after a `--`, so that later
 * refreshes never have to guess whether an argument is a path.
 */
export function normalizeSpec(spec: string[], cwd: string): string[] {
  const { kinds } = classify(spec, cwd)
  const prefix = git(["rev-parse", "--show-prefix"], { cwd }).trim()
  const rooted = spec.map((arg, i) => (prefix && kinds[i] === "path" ? prefixPathspec(prefix, arg) : arg))
  if (spec.includes("--") || !kinds.includes("path")) return rooted
  return [...rooted.filter((_, i) => kinds[i] !== "path"), "--", ...rooted.filter((_, i) => kinds[i] === "path")]
}

function mergeBase(cwd: string, a: string, b: string): string {
  return git(["merge-base", a, b], { cwd }).trim()
}

function indexFile(cwd: string): string {
  return git(["rev-parse", "--path-format=absolute", "--git-path", "index"], { cwd }).trim()
}

export function indexTree(cwd: string): string {
  const out = gitTry(["write-tree"], { cwd })
  if (out === null) throw new Error("Cannot snapshot the index while it has unresolved conflicts")
  return out.trim()
}

/** Tree of the tracked files in the worktree, built in a scratch index so the real one is untouched. */
export function worktreeTree(cwd: string): string {
  const dir = mkdtempSync(join(tmpdir(), "fdbk-index-"))
  try {
    const scratch = join(dir, "index")
    const real = indexFile(cwd)
    if (existsSync(real)) copyFileSync(real, scratch)
    const env = { GIT_INDEX_FILE: scratch }
    const toplevel = git(["rev-parse", "--show-toplevel"], { cwd }).trim()
    git(["add", "-u", "--", "."], { cwd: toplevel, env })
    return git(["write-tree"], { cwd: toplevel, env }).trim()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

function rangeSides(cwd: string, rev: string): Resolved | null {
  const triple = /^(.*?)\.\.\.(.*)$/.exec(rev)
  if (triple) {
    const a = resolveCommitish(cwd, triple[1] || "HEAD")
    const b = resolveCommitish(cwd, triple[2] || "HEAD")
    return { base: mergeBase(cwd, a, b), head: b }
  }
  const double = /^(.*?)\.\.(.*)$/.exec(rev)
  if (double) {
    return { base: resolveCommitish(cwd, double[1] || "HEAD"), head: resolveCommitish(cwd, double[2] || "HEAD") }
  }
  if (rev.endsWith("^!")) {
    const head = resolveCommitish(cwd, rev.slice(0, -2))
    const parent = gitTry(["rev-parse", "--verify", "--quiet", `${head}^`], { cwd })?.trim()
    return { base: parent || emptyTree(cwd), head }
  }
  return null
}

/** Resolve SPEC in worktree CWD to the two objects `git diff SPEC` would compare. */
export function resolveSpec(spec: string[], cwd: string): Resolved {
  const { revs, cached, mergeBase: useMergeBase } = parseSpec(spec, cwd)
  const workingSide = () => (cached ? indexTree(cwd) : worktreeTree(cwd))

  if (revs.length === 0) {
    return cached ? { base: resolveCommitish(cwd, "HEAD"), head: indexTree(cwd) } : { base: indexTree(cwd), head: worktreeTree(cwd) }
  }
  if (revs.length === 1) {
    const rev = revs[0]!
    const range = rangeSides(cwd, rev)
    if (range) return range
    const commit = resolveCommitish(cwd, rev)
    const base = useMergeBase ? mergeBase(cwd, commit, resolveCommitish(cwd, "HEAD")) : commit
    return { base, head: workingSide() }
  }
  const a = resolveCommitish(cwd, revs[0]!)
  const b = resolveCommitish(cwd, revs[1]!)
  return { base: useMergeBase ? mergeBase(cwd, a, b) : a, head: b }
}
