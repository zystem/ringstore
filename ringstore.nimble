# Package

version       = "0.0.1"
author        = "zystem"
description   = "Small replicated store for node and container resource metrics"
license       = "MIT"
srcDir        = "src"
bin           = @["ringstore"]

# Dependencies

# nim-bearssl from the fork with TLS 1.3 (zystem/BearSSL underneath), pinned to a commit: v0.3.1.4, BearSSL v0.6.1-tls13.4.
requires "nim >= 2.2.4",
         "https://github.com/zystem/nim-bearssl#24c74180291842d636d123131d2118ac4f19134f"
