## Label selectors, as Kubernetes writes them in `?labelSelector=`: requirements
## separated by commas, each one of
##
##   key           the label exists            !key          it does not exist
##   key=value     it equals (also ==)         key!=value    it differs or is absent
##   key in (a,b)  it is one of them           key notin (a,b)  it is none of them, or absent
##
## `key>n` and `key<n` are not supported (a ValueError). An empty selector
## matches everything. The labels of a pod are one string, "key=value\n" per
## label (a label key has no `=` and a value has no line end), which is how
## they are kept (snapshot.nim): one string per pod and nothing else.

import std/strutils

type
  Op* = enum opEq, opNe, opIn, opNotIn, opExists, opNotExists
  Requirement* = object
    key*: string
    op*: Op
    values*: seq[string]
  Selector* = seq[Requirement]

proc packLabels*(pairs: openArray[(string, string)]): string =
  for (k, v) in pairs:
    result.add k & "=" & v & "\n"

proc labelValue(labels, key: string, value: var string): bool =
  ## The value of `key` in the packed labels.
  var at = 0
  while at < labels.len:
    var e = labels.find('\n', at)
    if e < 0: e = labels.len
    let eq = labels.find('=', at)
    if eq > at and eq < e and eq - at == key.len and labels.continuesWith(key, at):
      value = labels[eq + 1 ..< e]
      return true
    at = e + 1
  false

proc splitTop(s: string): seq[string] =
  ## Splits at the commas outside parentheses.
  var depth = 0
  var cur = ""
  for ch in s:
    if ch == '(': inc depth
    elif ch == ')': dec depth
    if ch == ',' and depth == 0:
      result.add cur
      cur = ""
    else: cur.add ch
  if depth != 0: raise newException(ValueError, "unbalanced parentheses in the selector")
  result.add cur

proc parseSet(s: string): seq[string] =
  let t = s.strip
  if not (t.startsWith("(") and t.endsWith(")")):
    raise newException(ValueError, "a set is written (a,b): " & s)
  for v in t[1 .. ^2].split(','): result.add v.strip

proc parseRequirement(raw: string): Requirement =
  let r = raw.strip
  if r.len == 0: raise newException(ValueError, "empty requirement in the selector")
  if r[0] == '!':
    return Requirement(key: r[1 .. ^1].strip, op: opNotExists)
  for word in [" notin ", " in "]:      # "notin" first: " in " is in " notin "'s tail only without the n
    let i = r.find(word)
    let j = r.find(word.strip & "(")    # key in(a,b): no space before the parenthesis
    if i > 0:
      return Requirement(key: r[0 ..< i].strip, op: (if word == " in ": opIn else: opNotIn),
                         values: parseSet(r[i + word.len .. ^1]))
    if j > 0 and r[j - 1] == ' ' and r.find('=') < 0:
      return Requirement(key: r[0 ..< j].strip, op: (if word == " in ": opIn else: opNotIn),
                         values: parseSet(r[j + word.strip.len .. ^1]))
  if '<' in r or '>' in r:
    raise newException(ValueError, "the selector operators < and > are not supported: " & r)
  let ne = r.find("!=")
  if ne > 0:
    return Requirement(key: r[0 ..< ne].strip, op: opNe, values: @[r[ne + 2 .. ^1].strip])
  let eq = r.find('=')
  if eq > 0:
    let skip = if r.continuesWith("==", eq): 2 else: 1
    return Requirement(key: r[0 ..< eq].strip, op: opEq, values: @[r[eq + skip .. ^1].strip])
  if eq == 0: raise newException(ValueError, "no key in: " & r)
  if ' ' in r: raise newException(ValueError, "cannot parse the requirement: " & r)
  Requirement(key: r, op: opExists)

proc parseSelector*(s: string): Selector =
  ## Raises ValueError with a message that can be shown to the client.
  if s.strip.len == 0: return
  for part in splitTop(s):
    let q = parseRequirement(part)
    if q.key.len == 0: raise newException(ValueError, "no key in: " & part.strip)
    result.add q

proc matches*(sel: Selector, labels: string): bool =
  for q in sel:
    var v = ""
    let has = labelValue(labels, q.key, v)
    let ok = case q.op
      of opExists: has
      of opNotExists: not has
      of opEq: has and v == q.values[0]
      of opNe: not has or v != q.values[0]
      of opIn: has and v in q.values
      of opNotIn: not has or v notin q.values
    if not ok: return false
  true
