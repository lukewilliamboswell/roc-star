# Third-party software in the dashboard

This file covers the software compiled into or served with the roc-star
dashboard, which the host library of each target in a platform bundle embeds. It
names each package, its license and its copyright holders, and gives the license
texts that must travel with copies. `THIRD_PARTY_LICENSES.md` does the same for
the native libraries in the bundle.

| Component | SBOM component | License |
| --- | --- | --- |
| [roc-signals](https://github.com/lukewilliamboswell/roc-signals), with its browser runtime | `roc-signals` 0.10.1 | UPL-1.0. Copyright © 2026 Luke Boswell |
| [roc-signals engine](https://github.com/lukewilliamboswell/roc-signals) | `roc-signals-engine` 0.10.1 | UPL-1.0. Copyright © 2026 Luke Boswell |
| [roc-cbor](https://github.com/lukewilliamboswell/roc-cbor) | `roc-cbor` 0.6.3 | UPL-1.0. Copyright © 2026 Heorhii Bulakh and subsequent roc-cbor authors &lt;github.com/Karakatiza666/roc-cbor/graphs/contributors&gt; |
| [roc-parser](https://github.com/lukewilliamboswell/roc-parser) | `roc-parser` 6.0.0-rc.5 | UPL-1.0. Copyright © 2023 Luke Boswell and subsequent authors &lt;https://github.com/lukewilliamboswell/roc-parser/graphs/contributors&gt; |
| [roc-graph-layout](https://github.com/lukewilliamboswell/roc-graph-layout) | `roc-graph-layout` 0.5.0 | UPL-1.0. Copyright © 2026 Luke Boswell and subsequent roc-graph-layout authors &lt;https://github.com/lukewilliamboswell/roc-graph-layout/graphs/contributors&gt; |
| [roc-lang/unicode](https://github.com/roc-lang/unicode) | `roc-unicode` 4.3.3 | UPL-1.0 AND Unicode-3.0. Copyright © 2019 Richard Feldman and subsequent Roc authors &lt;roc-lang.org/authors&gt;; its character data is Copyright © 1991-2026 Unicode, Inc. |

The `platform/Url.roc` module of roc-signals derives from
[basic-webserver](https://github.com/roc-lang/basic-webserver), Copyright © 2023
Richard Feldman and subsequent Roc authors, under UPL-1.0. The browser host of
roc-signals is compiled by Zig and can contain code from Zig's standard library;
Zig's license is in `THIRD_PARTY_LICENSES.md`.

# License texts

## UPL-1.0

The copyright notice that the text refers to is the one in the table.

```text
The Universal Permissive License (UPL), Version 1.0

Subject to the condition set forth below, permission is hereby granted to any person obtaining a copy of this software, associated documentation and/or data (collectively the "Software"), free of charge and under any and all copyright rights in the Software, and any and all patent rights owned or freely licensable by each licensor hereunder covering either (i) the unmodified Software as contributed to or provided by such licensor, or (ii) the Larger Works (as defined below), to deal in both

(a) the Software, and

(b) any piece of software and/or hardware listed in the lrgrwrks.txt file if one is included with the Software (each a “Larger Work” to which the Software is contributed by such licensors),

without restriction, including without limitation the rights to copy, create derivative works of, display, perform, and distribute the Software and make, use, sell, offer for sale, import, export, have made, and have sold the Software and the Larger Work(s), and to sublicense the foregoing rights on either these or other terms.

This license is subject to the following condition:

The above copyright notice and either this complete permission notice or at a minimum a reference to the UPL must be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

## Unicode-3.0

```text
UNICODE LICENSE V3

COPYRIGHT AND PERMISSION NOTICE

Copyright © 1991-2026 Unicode, Inc.

NOTICE TO USER: Carefully read the following legal agreement. BY
DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.

Permission is hereby granted, free of charge, to any person obtaining a
copy of data files and any associated documentation (the "Data Files") or
software and any associated documentation (the "Software") to deal in the
Data Files or Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, and/or sell
copies of the Data Files or Software, and to permit persons to whom the
Data Files or Software are furnished to do so, provided that either (a)
this copyright and permission notice appear with all copies of the Data
Files or Software, or (b) this copyright and permission notice appear in
associated Documentation.

THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
THIRD PARTY RIGHTS.

IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
FILES OR SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall
not be used in advertising or otherwise to promote the sale, use or other
dealings in these Data Files or Software without prior written
authorization of the copyright holder.
```
