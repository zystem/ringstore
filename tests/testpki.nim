## Test keys and certificates, made with `openssl` in a directory. openssl is
## started with an argument list, never through a shell (Nim has no way to
## make X.509 certificates itself). Names are fixed by the tests.

import std/[os, osproc, streams, strutils]

proc openssl*(dir: string, args: varargs[string]) =
  let p = startProcess("openssl", workingDir = dir, args = @args,
                       options = {poUsePath, poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  doAssert code == 0, "openssl " & args.join(" ") & "\n" & output

proc makeCa*(dir, name: string) =
  ## An EC P-256 CA, valid for 2 days: <name>.key, <name>.pem.
  openssl(dir, "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", name & ".key")
  openssl(dir, "req", "-x509", "-new", "-key", name & ".key", "-subj", "/CN=" & name,
          "-days", "2", "-out", name & ".pem")

proc makeIntermediate*(dir, ca, name: string) =
  ## An EC P-256 intermediate CA signed by CA `ca`: <name>.key, <name>.pem (CA:TRUE).
  openssl(dir, "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", name & ".key")
  openssl(dir, "req", "-new", "-key", name & ".key", "-subj", "/CN=" & name, "-out", name & ".csr")
  writeFile(dir / name & ".ext", "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n")
  openssl(dir, "x509", "-req", "-in", name & ".csr", "-CA", ca & ".pem", "-CAkey", ca & ".key",
          "-CAcreateserial", "-days", "2", "-extfile", name & ".ext", "-out", name & ".pem")

proc makeCert*(dir, ca, name, san: string) =
  ## A certificate for server and client use with DNS name `san`, from CA `ca`.
  openssl(dir, "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", name & ".key")
  openssl(dir, "req", "-new", "-key", name & ".key", "-subj", "/CN=" & name,
          "-out", name & ".csr")
  writeFile(dir / name & ".ext", "subjectAltName=DNS:" & san &
            "\nextendedKeyUsage=serverAuth,clientAuth\n")
  openssl(dir, "x509", "-req", "-in", name & ".csr", "-CA", ca & ".pem", "-CAkey", ca & ".key",
          "-CAcreateserial", "-days", "2", "-extfile", name & ".ext", "-out", name & ".pem")
