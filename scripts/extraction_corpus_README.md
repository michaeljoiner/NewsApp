# Extraction corpus regression test

Checks the Readability+cleanup pipeline against real articles from the
user's feeds. Run before releases that touch HydratedPageLoader.

1. Build a URL list (feed name TAB url per line), e.g. two article links
   per feed from feeds.json.
2. Extract the cleanup JS from HydratedPageLoader.swift:
   python3 -c "import re; s=open('Sources/NewsApp/Services/HydratedPageLoader.swift').read(); print(re.search(r'let script = source \+ \"\"\"\n(.*?)\n        \"\"\"', s, re.S).group(1).replace('\\\\\\\\','\\\\'))" > /tmp/cleanup.js
3. swift scripts/extraction_corpus_harness.swift urls.txt outdir /tmp/cleanup.js
4. python3 scripts/extraction_corpus_lint.py outdir

Target: 100% clean among extracted; THIN entries should only be video
pages, comics, and section pages (the app hydrates or web-views those).

## Offline XCTest harness (production code, cached pages)

`Tests/NewsAppTests/ReaderCorpusHarnessTests.swift` runs the real pipeline —
`ReaderExtractor`, the static Readability pass with its cleanup script
(`HydratedPageLoader.extractArticleDetailed(html:)`), and
`ReaderDocument.sanitizedBody` — over pages cached on disk, so iterations are
repeatable and offline. Skipped unless the environment names a corpus:

    READER_CORPUS_DIR=<dir with manifest.jsonl + html/<id>.html> \
    READER_CORPUS_OUT=<out dir> [READER_CORPUS_ONLY=id,id] [READER_CORPUS_NO_RB=1] [READER_CORPUS_LIVE=1] \
    swift test --filter ReaderCorpusHarnessTests/testCorpusPages

Each `manifest.jsonl` line is `{"id","url","title","author","imageURL"}`
(title/author/imageURL as the feed stored them, so hero and headline dedupe
behave as in the app). `READER_STORED_MANIFEST` (lines with `id`, `path` to a
content/*.json payload, `title`, `author`, `imageURL`, `link`) re-renders
already-stored payloads through `sanitizedBody` via `testCorpusStoredPayloads`.
Output per article: `t1`/`rb`/`live` → `html` (tier output), `final`
(sanitized reader body) and `finalText`. Build with `-Xswiftc -O` for
realistic timings (`t1ms`, `extractms`, `rbms`).
