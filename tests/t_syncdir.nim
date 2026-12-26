## `syncDir` returns whether the folder reached the disk (before, it dropped the result of `fsync`, so a
## rename could be called durable when it was not). `include` gives the test the private proc. Results:
## build/t_syncdir.xml (JUnit).

import std/[os, streams, unittest]
include ringstore/store

let junit = newJUnitOutputFormatter(newFileStream("build/t_syncdir.xml", fmWrite))
addOutputFormatter(junit)

suite "syncDir":
  test "a folder of the disk is synced":
    let dir = getTempDir() / "ringstore-t-syncdir"
    removeDir(dir)
    createDir(dir)
    check syncDir(dir)
    removeDir(dir)

  test "a folder that does not exist is a failure":
    check not syncDir(getTempDir() / "ringstore-t-syncdir-missing" / "x")

  test "a file system that refuses fsync on a folder is a failure (procfs answers EINVAL)":
    check dirExists("/proc/self")
    check not syncDir("/proc/self")

junit.close()
removeDir(getTempDir() / "ringstore-t-syncdir")
quit(if programResult == 0: 0 else: 1)
