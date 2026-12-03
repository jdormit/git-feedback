import { afterEach, beforeEach, describe, expect, test } from "bun:test"
import { emptyTree, readLines } from "../src/git"
import { mkdtempSync, rmSync, symlinkSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join } from "node:path"
import { parseSpec, resolveSpec, normalizeSpec } from "../src/target"
import { lines, makeRepo, type TestRepo } from "./helpers"

let repo: TestRepo
let c1: string
let c2: string

beforeEach(() => {
  repo = makeRepo()
  c1 = repo.commit("one", { "a.txt": lines(5), "dir/b.txt": "b\n" })
  c2 = repo.commit("two", { "a.txt": lines(6) })
})
afterEach(() => repo.cleanup())

describe("parseSpec", () => {
  test("separates options, revisions and paths", () => {
    expect(parseSpec(["--cached", "-w", "HEAD", "dir"], repo.dir)).toEqual({
      revs: ["HEAD"],
      paths: ["dir"],
      cached: true,
      mergeBase: false,
    })
    expect(parseSpec(["main...HEAD", "--", "a.txt"], repo.dir).paths).toEqual(["a.txt"])
  })

  test("rejects unsupported forms", () => {
    expect(() => parseSpec(["--no-index", "x", "y"], repo.dir)).toThrow()
    expect(() => parseSpec(["a", "b", "c"].map(() => "HEAD"), repo.dir)).toThrow()
  })

  test("rejects arguments that are neither revisions nor paths", () => {
    const ambiguous = /ambiguous argument 'gone': unknown revision or path not in the working tree/
    expect(() => parseSpec(["gone"], repo.dir)).toThrow(ambiguous)
    expect(() => parseSpec(["HEAD", "gone"], repo.dir)).toThrow(ambiguous)
    expect(() => parseSpec(["gone...main"], repo.dir)).toThrow(/ambiguous argument 'gone...main'/)
    expect(() => parseSpec(["main..gone"], repo.dir)).toThrow(/ambiguous argument 'main..gone'/)
    expect(() => parseSpec(["gone", "--", "a.txt"], repo.dir)).toThrow(/bad revision 'gone'/)
  })

  test("accepts existing paths and pathspecs without --", () => {
    expect(parseSpec(["HEAD", "a.txt", "dir/b.txt"], repo.dir).paths).toEqual(["a.txt", "dir/b.txt"])
    expect(parseSpec(["*.txt", ":(glob)dir/**"], repo.dir).paths).toEqual(["*.txt", ":(glob)dir/**"])
    expect(parseSpec(["--", "gone"], repo.dir).paths).toEqual(["gone"])
    expect(parseSpec([`${repo.dir}/a.txt`], repo.dir).paths).toEqual([`${repo.dir}/a.txt`])
  })

  test("accepts paths relative to a subdirectory", () => {
    expect(parseSpec(["HEAD", "b.txt"], join(repo.dir, "dir")).paths).toEqual(["b.txt"])
  })

  test("accepts tracked paths that were deleted from the worktree", () => {
    rmSync(join(repo.dir, "a.txt"))
    expect(parseSpec(["HEAD", "a.txt"], repo.dir).paths).toEqual(["a.txt"])
    repo.git("rm", "-q", "--cached", "a.txt")
    expect(parseSpec(["HEAD", "a.txt"], repo.dir).paths).toEqual(["a.txt"])
  })
})

describe("normalizeSpec", () => {
  test("rewrites paths given from a subdirectory to be relative to the worktree root", () => {
    const sub = join(repo.dir, "dir")
    expect(normalizeSpec(["--cached", "--", ".", "../a.txt", ":(top)x", ":/y"], sub)).toEqual([
      "--cached",
      "--",
      "dir",
      "a.txt",
      ":(top)x",
      ":/y",
    ])
  })

  test("rewrites magic pathspecs that are relative to the subdirectory", () => {
    const sub = join(repo.dir, "dir")
    expect(normalizeSpec(["HEAD", "--", ":!gen", ":^gen", ":(exclude,icase)gen", ":(glob)**/x"], sub)).toEqual([
      "HEAD",
      "--",
      ":!dir/gen",
      ":^dir/gen",
      ":(exclude,icase)dir/gen",
      ":(glob)dir/**/x",
    ])
  })

  test("finds the subdirectory through a symlink", () => {
    const link = join(mkdtempSync(join(tmpdir(), "fdbk-link-")), "sub")
    symlinkSync(join(repo.dir, "dir"), link)
    try {
      expect(normalizeSpec(["HEAD", "--", "b.txt"], link)).toEqual(["HEAD", "--", "dir/b.txt"])
    } finally {
      rmSync(dirname(link), { recursive: true, force: true })
    }
  })

  test("moves paths given without -- after one, so later refreshes don't depend on them existing", () => {
    expect(normalizeSpec(["HEAD", "dir/", "./a.txt", "--cached"], repo.dir)).toEqual(["HEAD", "--cached", "--", "dir/", "./a.txt"])
    expect(normalizeSpec(["HEAD", "b.txt"], join(repo.dir, "dir"))).toEqual(["HEAD", "--", "dir/b.txt"])
    expect(normalizeSpec(["main...HEAD", "-w"], repo.dir)).toEqual(["main...HEAD", "-w"])
  })

  test("rejects specs that do not parse", () => {
    expect(() => normalizeSpec(["gone"], repo.dir)).toThrow(/ambiguous argument 'gone'/)
  })
})

describe("resolveSpec", () => {
  test("two-dot, three-dot and ^! ranges resolve to commits", () => {
    repo.git("checkout", "-q", "-b", "feature")
    const c3 = repo.commit("three", { "a.txt": lines(7) })
    repo.git("checkout", "-q", "main")
    const c4 = repo.commit("four", { "other.txt": "o\n" })
    expect(resolveSpec(["main..feature"], repo.dir)).toEqual({ base: c4, head: c3 })
    expect(resolveSpec(["main...feature"], repo.dir)).toEqual({ base: c2, head: c3 })
    expect(resolveSpec([`${c2}^!`], repo.dir)).toEqual({ base: c1, head: c2 })
    expect(resolveSpec([c1, c2], repo.dir)).toEqual({ base: c1, head: c2 })
    expect(resolveSpec(["--merge-base", "feature", "main"], repo.dir)).toEqual({ base: c2, head: c4 })
  })

  test("a root commit diffs against the empty tree", () => {
    expect(resolveSpec([`${c1}^!`], repo.dir)).toEqual({ base: emptyTree(repo.dir), head: c1 })
  })

  test("the worktree and index become snapshot trees", () => {
    repo.write("a.txt", "staged\n")
    repo.git("add", "a.txt")
    repo.write("a.txt", "unstaged\n")

    const unstaged = resolveSpec([], repo.dir)
    expect(readLines(repo.dir, unstaged.base, "a.txt")).toEqual(["staged"])
    expect(readLines(repo.dir, unstaged.head, "a.txt")).toEqual(["unstaged"])

    const staged = resolveSpec(["--cached"], repo.dir)
    expect(staged.base).toBe(c2)
    expect(readLines(repo.dir, staged.head, "a.txt")).toEqual(["staged"])

    const vsHead = resolveSpec(["HEAD"], repo.dir)
    expect(vsHead.base).toBe(c2)
    expect(readLines(repo.dir, vsHead.head, "a.txt")).toEqual(["unstaged"])

    expect(repo.git("status", "--porcelain")).toBe("MM a.txt\n")
  })

  test("snapshots are stable when nothing changes", () => {
    repo.write("a.txt", "edited\n")
    expect(resolveSpec(["HEAD"], repo.dir)).toEqual(resolveSpec(["HEAD"], repo.dir))
  })
})
