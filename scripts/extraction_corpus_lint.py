import json, re, glob, sys

BIO_VERB = re.compile(r"\b(?:is (?:a|an|the) [\w ]{0,40}?(?:writer|reporter|editor|journalist|correspondent|columnist|contributor|analyst|anchor|producer|host)|covers?\b|has (?:covered|reported|written)\b|reports? on\b|writes? about\b)", re.I)
BIO_TENURE = re.compile(r"\b(?:joined [A-Z][\w.]{1,20} in (?:19|20)\d{2}|since (?:19|20)\d{2}|can be (?:heard|seen)\b|lives in|based in)", re.I)
NAME_START = re.compile(r"^[A-Z][\w.'’-]+ [A-Z][\w.'’-]+")

LINE_JUNK = [
    (re.compile(r"^\s*advertisement\s*$", re.I | re.M), "advertisement line"),
    (re.compile(r"^\s*(?:sign up|subscribe)(?: for| to)? [^\n]{0,80}$", re.I | re.M), "signup/subscribe line"),
    (re.compile(r"^\s*sign up for[^\n]{0,100}newsletter[^\n]{0,40}$", re.I | re.M), "newsletter CTA line"),
    (re.compile(r"^\s*related:?\s*$", re.I | re.M), "related label"),
    (re.compile(r"^\s*read (?:more|next|also)\b[^\n]{0,80}$", re.I | re.M), "read-more line"),
    (re.compile(r"^\s*share(?: this)?\s*$", re.I | re.M), "share line"),
    (re.compile(r"^\s*follow us\b", re.I | re.M), "follow-us line"),
    (re.compile(r"we use cookies|cookie policy|manage consent|consent preferences|privacy preferences", re.I), "cookie/consent text"),
    (re.compile(r"enable javascript|javascript is (?:disabled|required)", re.I), "js-wall text"),
    (re.compile(r"^\s*\d+\s*min(?:ute)?s? read\s*$", re.I | re.M), "min-read line"),
    (re.compile(r"^\s*\(?\d{1,2}:\d{2}\)?\s*$", re.M), "clip duration line"),
    (re.compile(r"^\s*skip to\b", re.I | re.M), "skip-to line"),
    (re.compile(r"^\s*(?:play|close|replay|watch|mute)\s*$", re.I | re.M), "player chrome line"),
    (re.compile(r"^\s*(?:photo|image)s? (?:by|:)\s", re.I | re.M), "photo credit line"),
    (re.compile(r"^[^\n]{0,60}\bgetty images\b[^\n]{0,60}$", re.I | re.M), "getty credit line"),
]
HTML_JUNK = [
    (re.compile(r"<li>\s*</li>"), "empty <li>"),
    (re.compile(r"<(ul|ol)>\s*</\1>"), "empty list"),
]

records = []
for f in sorted(glob.glob(sys.argv[1] + "/*.json"), key=lambda p: int(p.split("/")[-1].split(".")[0])):
    records.append(json.load(open(f)))

ok, thin, fail, fetchfail = [], [], [], []
NON_ARTICLE = re.compile(r"(\.atom$|/feed/?$|/sections/|story\.php|/sport/?$|/us-news/?$|/news/?$|theatlantic\.com/feed)")
skipped = 0
for r in records:
    tag = f'{r["feed"]}: {r["url"][:80]}'
    if NON_ARTICLE.search(r["url"]):
        skipped += 1
        continue
    if r.get("error") == "fetch-failed":
        fetchfail.append(tag); continue
    text = r.get("textContent") or ""
    if r.get("error") or len(text) < 400:
        thin.append(tag); continue
    reasons = []
    head = re.sub(r"\s+", " ", text[:600])
    # bio at the head
    for para in re.split(r"\n{1,}", head):
        p = para.strip()
        if 40 <= len(p) <= 800 and NAME_START.match(p) and BIO_VERB.search(p) and BIO_TENURE.search(p):
            reasons.append("author bio at head"); break
    for rx, label in LINE_JUNK:
        m = rx.search(text)
        if m: reasons.append(f"{label} [{m.group(0)[:60].strip()}]")
    for rx, label in HTML_JUNK:
        if rx.search(r.get("content") or ""): reasons.append(label)
    if reasons:
        fail.append((tag, reasons, head[:180]))
    else:
        ok.append(tag)

total = len(ok) + len(thin) + len(fail)
print(f"CLEAN: {len(ok)}  JUNK: {len(fail)}  THIN(<400ch, would hydrate): {len(thin)}  FETCH-FAIL: {len(fetchfail)}  N/A(section/feed URLs): {skipped}  of {len(records)}")
if total: print(f"clean rate among extracted: {len(ok)}/{len(ok)+len(fail)} = {100*len(ok)/max(1,len(ok)+len(fail)):.0f}%")
print()
for tag, reasons, head in fail:
    print("✗", tag)
    for reason in reasons[:4]: print("   -", reason)
    print("   head:", head.replace(chr(10), " ")[:140])
    print()
