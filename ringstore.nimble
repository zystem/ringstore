# Package

version       = "0.0.1"
author        = "zystem"
description   = "Small replicated store for node and container resource metrics"
license       = "MIT"
srcDir        = "src"
bin           = @["ringstore"]

# Dependencies

# nim-bearssl from the fork with TLS 1.3 (zystem/BearSSL underneath), pinned to a commit.
requires "nim >= 2.2.4",
         "https://github.com/zystem/nim-bearssl#33b8f42c6eb45944141e6885d6f1680ca8065f5b"
