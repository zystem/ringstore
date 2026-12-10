## The request of the HTTP client (http.nim): the bearer token of a Pod.
## Results: build/t_http.xml (JUnit).

import std/[os, streams, strutils, unittest]
import ringstore/http

let junit = newJUnitOutputFormatter(newFileStream("build/t_http.xml", fmWrite))
addOutputFormatter(junit)

let dir = getTempDir() / "ringstore-t-http"
createDir(dir)

suite "request":
  test "without a token file there is no Authorization header":
    let c = HttpClient(serverName: "kubernetes")
    let r = c.requestText("/api/v1/nodes", "application/json")
    check r.startsWith("GET /api/v1/nodes HTTP/1.1\r\nHost: kubernetes\r\n")
    check "Authorization" notin r
    check r.endsWith("\r\n\r\n")

  test "the token is read at every request, so a replaced token is used":
    let f = dir / "token"
    var c = HttpClient(serverName: "kubernetes", tokenFile: f)
    writeFile(f, "first-token\n")
    check "\r\nAuthorization: Bearer first-token\r\n" in c.requestText("/x", "a/b")
    writeFile(f, "second-token")
    check "\r\nAuthorization: Bearer second-token\r\n" in c.requestText("/x", "a/b")
    check "first-token" notin c.requestText("/x", "a/b")

  test "a missing, empty or multi-line token is an error, never sent":
    let f = dir / "bad"
    var c = HttpClient(serverName: "kubernetes", tokenFile: f)
    expect(IOError): discard c.requestText("/x", "a/b")
    writeFile(f, "\n")
    expect(HttpError): discard c.requestText("/x", "a/b")
    writeFile(f, "abc\r\nX-Injected: 1")
    expect(HttpError): discard c.requestText("/x", "a/b")

junit.close()
removeDir(dir)
quit(if programResult == 0: 0 else: 1)
