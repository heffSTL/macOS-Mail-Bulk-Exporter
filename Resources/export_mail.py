#!/usr/bin/env python3
"""
export_mail.py - Export Apple Mail messages to text-searchable PDF / DOCX / RTF / HTML.

Reads Mail's own .emlx files from ~/Library/Mail (no need to drive the Mail app,
so it is fast and works on tens of thousands of messages). Python 3 standard
library only. Uses tools already on macOS / commonly installed:
  - PDF  : Google Chrome / Chromium / Microsoft Edge / Brave in headless mode
           (best fidelity: real browser rendering of HTML email)
  - DOCX/RTF : macOS built-in `textutil`
  - HTML : no external tool needed

SETUP (one time)
  System Settings > Privacy & Security > Full Disk Access > enable your
  Terminal app (Terminal, iTerm, etc.). Without this macOS blocks ~/Library/Mail.

EXAMPLES
  python3 export_mail.py --list                          # show mailboxes + counts
  python3 export_mail.py -o ~/MailExport                 # everything, PDF
  python3 export_mail.py -o ~/MailExport -m "Inbox"      # mailboxes whose path contains "Inbox"
  python3 export_mail.py -o ~/MailExport -m Receipts --since 2024-01-01 --until 2024-12-31
  python3 export_mail.py -o ~/MailExport -f docx
  python3 export_mail.py -o ~/MailExport --attachments   # also save attachments
  python3 export_mail.py -o ~/MailExport -j 4            # 4 parallel PDF renders

Tip: quit Mail first or copy ~/Library/Mail elsewhere and pass --source, so the
files aren't changing while you read them. The script never modifies Mail data.
"""
import argparse
import base64
import concurrent.futures as cf
import email
import email.policy
import email.utils
import hashlib
import html
import json
import os
import plistlib
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

CHROME_CANDIDATES = [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    "/Applications/Arc.app/Contents/MacOS/Arc",
]


# ----------------------------------------------------------------- discovery
def find_mail_root(override=None):
    if override:
        return Path(override).expanduser()
    base = Path.home() / "Library" / "Mail"
    versions = sorted(base.glob("V*"), key=lambda p: int(re.sub(r"\D", "", p.name) or 0))
    if not versions:
        sys.exit(f"No Mail data found in {base}. Is Full Disk Access enabled for this terminal?")
    return versions[-1]


def mailbox_name(path: Path, root: Path):
    """Turn .../<acct>/Work.mbox/Clients.mbox/<guid>/Data/.../Messages/1.emlx
    into 'Work/Clients' (prefixed by account folder id)."""
    rel = path.relative_to(root).parts
    acct = rel[0][:8]
    boxes = [p[:-5] for p in rel if p.endswith(".mbox")]
    return acct, "/".join(boxes) if boxes else "Unknown"


def account_names():
    """Best effort: map the 8-character account folder IDs used in output paths to
    the account names shown in Mail. Returns {} if the macOS accounts database
    cannot be read (it is only used to make a GUI friendlier)."""
    names = {}
    db = Path.home() / "Library" / "Accounts" / "Accounts4.sqlite"
    try:
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=2)
        for ident, desc, user in con.execute(
                "SELECT ZIDENTIFIER, ZACCOUNTDESCRIPTION, ZUSERNAME FROM ZACCOUNT"):
            if ident:
                names[str(ident)[:8].upper()] = desc or user or str(ident)[:8]
        con.close()
    except Exception:
        pass
    return names


def folder_matches(key, args):
    """key is 'ACCT1234/Work/Clients'. Handles -m (substring) and --folder (exact path,
    with subfolders unless --no-subfolders)."""
    if not args.mailbox and not args.folder:
        return True
    low = key.lower()
    if args.mailbox and any(m.lower() in low for m in args.mailbox):
        return True
    for f in args.folder or []:
        f = f.strip("/").lower()
        if low == f or (not args.no_subfolders and low.startswith(f + "/")):
            return True
    return False


def iter_emlx(root: Path):
    for dirpath, _dirs, files in os.walk(root):
        for f in files:
            if f.endswith(".emlx") or f.endswith(".partial.emlx"):
                yield Path(dirpath) / f


# ------------------------------------------------------------------- parsing
def read_emlx(path: Path):
    raw = path.read_bytes()
    nl = raw.index(b"\n")
    length = int(raw[:nl].strip())
    body = raw[nl + 1: nl + 1 + length]
    msg = email.message_from_bytes(body, policy=email.policy.default)
    # Mail appends a plist with its own metadata, including when it received the message.
    received = None
    try:
        meta = plistlib.loads(raw[nl + 1 + length:])
        ts = meta.get("date-received") or meta.get("date-sent")
        if ts:
            received = datetime.fromtimestamp(float(ts), tz=timezone.utc)
    except Exception:
        pass
    if received is None:
        try:
            received = datetime.fromtimestamp(path.stat().st_mtime, tz=timezone.utc)
        except Exception:
            pass
    return msg, received


def hdr(msg, name):
    try:
        v = msg.get(name)
        return str(v) if v is not None else ""
    except Exception:
        return str(msg.get(name, "") or "")


def msg_date(msg):
    d = hdr(msg, "Date")
    try:
        dt = email.utils.parsedate_to_datetime(d)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt
    except Exception:
        return None


def safe(s, n=60):
    s = re.sub(r"[\\/:*?\"<>|\x00-\x1f]+", " ", s)
    s = re.sub(r"\s+", " ", s).strip(" .")
    return (s[:n].strip(" .")) or "no subject"


def cid_map(msg):
    m = {}
    for part in msg.walk():
        cid = part.get("Content-ID")
        if cid and part.get_content_maintype() == "image":
            try:
                data = part.get_payload(decode=True)
                if data:
                    b64 = base64.b64encode(data).decode()
                    m[cid.strip("<> ")] = f"data:{part.get_content_type()};base64,{b64}"
            except Exception:
                pass
    return m


def body_html(msg, allow_remote):
    part = msg.get_body(preferencelist=("html", "plain"))
    if part is None:
        return "<p><em>(no body)</em></p>"
    try:
        content = part.get_content()
    except Exception:
        payload = part.get_payload(decode=True) or b""
        content = payload.decode("utf-8", "replace")
    if part.get_content_type() == "text/plain":
        esc = html.escape(content)
        esc = re.sub(r"(https?://[^\s<>&]+)", r'<a href="\1">\1</a>', esc)
        return f'<pre style="white-space:pre-wrap;font-family:Menlo,Consolas,monospace;font-size:10pt">{esc}</pre>'
    content = re.sub(r"(?is)<script.*?</script>", "", content)
    cids = cid_map(msg)
    content = re.sub(
        r"cid:([^\"'\s)>]+)",
        lambda m: cids.get(m.group(1), m.group(0)),
        content,
    )
    # keep only <body> contents if there is a full document
    m = re.search(r"(?is)<body[^>]*>(.*)</body>", content)
    return m.group(1) if m else content


def body_text(msg):
    """Plain searchable text of the message body (HTML tags stripped)."""
    part = msg.get_body(preferencelist=("plain", "html"))
    if part is None:
        return ""
    try:
        content = part.get_content()
    except Exception:
        content = (part.get_payload(decode=True) or b"").decode("utf-8", "replace")
    if part.get_content_type() == "text/html":
        content = re.sub(r"(?is)<(script|style).*?</\1>", " ", content)
        content = re.sub(r"(?s)<[^>]+>", " ", content)
        content = html.unescape(content)
    return re.sub(r"\s+", " ", content)


def _any_match(needles, haystack):
    h = haystack.lower()
    return any(n.lower() in h for n in needles)


def passes_filters(msg, args):
    """Every filter given must match (AND); within one filter, any value may match (OR)."""
    if args.from_ and not _any_match(args.from_, hdr(msg, "From")):
        return False
    if args.to and not _any_match(args.to, " ".join([hdr(msg, "To"), hdr(msg, "Cc")])):
        return False
    subject = hdr(msg, "Subject")
    if args.subject and not _any_match(args.subject, subject):
        return False
    if args.not_subject and _any_match(args.not_subject, subject):
        return False
    if args.text:
        haystack = subject + " " + body_text(msg)
        if not _any_match(args.text, haystack):
            return False
    return True


def external_attachment(emlx_path: Path, filename):
    """Mail can keep a message's attachments next to its Messages folder:
    .../Messages/1234.emlx  ->  .../Attachments/1234/<part>/<filename>"""
    if not filename:
        return None
    msg_id = emlx_path.name.split(".")[0]
    adir = emlx_path.parent.parent / "Attachments" / msg_id
    if not adir.is_dir():
        return None
    for f in adir.rglob("*"):
        if f.is_file() and f.name == filename:
            try:
                return f.read_bytes()
            except Exception:
                return None
    return None


def attachments_of(msg):
    out = []
    for part in msg.walk():
        fn = part.get_filename()
        if fn and not part.is_multipart():
            out.append(part)
    return out


def build_html(msg, mailbox, allow_remote):
    img_src = "data: https: http:" if allow_remote else "data:"
    csp = f"default-src 'none'; img-src {img_src}; style-src 'unsafe-inline'; font-src data:"
    rows = []
    for label in ("From", "To", "Cc", "Bcc", "Reply-To", "Date"):
        v = hdr(msg, label)
        if v:
            rows.append(f"<tr><th>{label}:</th><td>{html.escape(v)}</td></tr>")
    atts = attachments_of(msg)
    if atts:
        names = ", ".join(html.escape(a.get_filename() or "") for a in atts)
        rows.append(f"<tr><th>Attachments:</th><td>{names}</td></tr>")
    rows.append(f"<tr><th>Mailbox:</th><td>{html.escape(mailbox)}</td></tr>")
    subject = html.escape(hdr(msg, "Subject") or "(no subject)")
    return f"""<!DOCTYPE html>
<html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="{csp}">
<title>{subject}</title>
<style>
 @page {{ margin: 0.7in; }}
 body {{ font-family: -apple-system, Helvetica, Arial, sans-serif; font-size: 11pt; color:#111; }}
 .hdr {{ border-bottom: 1px solid #999; margin-bottom: 14px; padding-bottom: 8px; }}
 .hdr h1 {{ font-size: 15pt; margin: 0 0 8px 0; }}
 .hdr table {{ border-collapse: collapse; font-size: 9.5pt; }}
 .hdr th {{ text-align: right; vertical-align: top; padding: 1px 8px 1px 0; color:#555; font-weight: 600; white-space: nowrap; }}
 .hdr td {{ padding: 1px 0; word-break: break-word; }}
 img {{ max-width: 100%; height: auto; }}
 .msg {{ overflow-wrap: anywhere; }}
</style></head><body>
<div class="hdr"><h1>{subject}</h1><table>{''.join(rows)}</table></div>
<div class="msg">{body_html(msg, allow_remote)}</div>
</body></html>"""


# --------------------------------------------------------------- conversion
def find_chrome(explicit=None):
    if explicit:
        return explicit
    for c in CHROME_CANDIDATES:
        if os.path.exists(c):
            return c
    for name in ("google-chrome", "chromium", "chromium-browser", "microsoft-edge"):
        p = shutil.which(name)
        if p:
            return p
    return None


def to_pdf(html_path: Path, pdf_path: Path, chrome):
    with tempfile.TemporaryDirectory() as prof:
        cmd = [
            chrome, "--headless=new", "--disable-gpu", "--no-sandbox",
            "--no-pdf-header-footer", f"--user-data-dir={prof}",
            f"--print-to-pdf={pdf_path}", html_path.resolve().as_uri(),
        ]
        r = subprocess.run(cmd, capture_output=True, timeout=120)
        if not pdf_path.exists():
            raise RuntimeError(r.stderr.decode("utf-8", "replace")[-300:])


def to_textutil(html_path: Path, out_path: Path, fmt):
    r = subprocess.run(
        ["textutil", "-convert", fmt, "-output", str(out_path), str(html_path)],
        capture_output=True, timeout=120,
    )
    if r.returncode != 0 or not out_path.exists():
        raise RuntimeError(r.stderr.decode("utf-8", "replace"))


# --------------------------------------------------------------------- main
def process(job):
    path, root, args, chrome = job
    try:
        acct, box = mailbox_name(path, root)
        msg, received = read_emlx(path)
        # Prefer the message's own Date header; if it is missing or unreadable,
        # fall back to the date Mail recorded, so --since/--until always apply.
        dt = msg_date(msg) or received
        if dt:
            local = dt.astimezone()
            if args.since and local.date() < args.since:
                return "skip", path
            if args.until and local.date() > args.until:
                return "skip", path
            stamp = local.strftime("%Y-%m-%d_%H%M%S")
        else:
            if args.since or args.until:
                return "skip", path  # cannot prove it is in range
            stamp = "0000-00-00_000000"
        if not passes_filters(msg, args):
            return "skip", path
        outdir = Path(args.output) / safe(acct, 8) / Path(*[safe(p, 80) for p in box.split("/")])
        outdir.mkdir(parents=True, exist_ok=True)
        h = hashlib.sha1(str(path).encode()).hexdigest()[:6]
        stem = f"{stamp}_{safe(hdr(msg, 'Subject'))}_{h}"
        final = outdir / f"{stem}.{args.format}"
        if final.exists() and not args.overwrite:
            return "exists", path

        page = build_html(msg, box, args.remote_images)
        with tempfile.TemporaryDirectory() as td:
            hp = Path(td) / "m.html"
            hp.write_text(page, encoding="utf-8")
            if args.format == "html":
                shutil.copy(hp, final)
            elif args.format == "pdf":
                to_pdf(hp, final, chrome)
            else:
                to_textutil(hp, final, args.format)
        if dt:
            ts = dt.timestamp()
            os.utime(final, (ts, ts))

        if args.attachments:
            adir = outdir / f"{stem}_attachments"
            for i, a in enumerate(attachments_of(msg)):
                name = safe(a.get_filename(), 100)
                data = a.get_payload(decode=True)
                if not data:
                    # Mail often stores attachments outside the .emlx file
                    data = external_attachment(path, a.get_filename())
                if data:  # only create the folder when there is something to put in it
                    adir.mkdir(exist_ok=True)
                    (adir / f"{i+1}_{name}").write_bytes(data)
        return "ok", path
    except Exception as e:
        return f"error: {e}", path


def parse_date(s):
    return datetime.strptime(s, "%Y-%m-%d").date()


def main():
    ap = argparse.ArgumentParser(description="Export Apple Mail messages to searchable files.")
    ap.add_argument("-o", "--output", help="output folder")
    ap.add_argument("-f", "--format", choices=["pdf", "docx", "rtf", "html"], default="pdf")
    ap.add_argument("-m", "--mailbox", action="append",
                    help="only mailboxes whose path contains this text (repeatable, case-insensitive)")
    ap.add_argument("--folder", action="append", metavar="KEY",
                    help="exact mailbox as shown by --list (e.g. ABCD1234/Work/Clients); repeatable. "
                         "Includes its subfolders unless --no-subfolders is given")
    ap.add_argument("--no-subfolders", action="store_true",
                    help="with --folder: do not include subfolders")
    ap.add_argument("--from", dest="from_", action="append", metavar="TEXT",
                    help="only messages whose From contains TEXT (name or address; repeatable = any of)")
    ap.add_argument("--to", action="append", metavar="TEXT",
                    help="only messages whose To or Cc contains TEXT (repeatable = any of)")
    ap.add_argument("--subject", action="append", metavar="TEXT",
                    help="only messages whose subject contains TEXT (repeatable = any of)")
    ap.add_argument("--not-subject", action="append", metavar="TEXT",
                    help="skip messages whose subject contains TEXT (repeatable)")
    ap.add_argument("--text", action="append", metavar="TEXT",
                    help="only messages whose subject or body contains TEXT (repeatable = any of)")
    ap.add_argument("--since", type=parse_date, help="YYYY-MM-DD")
    ap.add_argument("--until", type=parse_date, help="YYYY-MM-DD")
    ap.add_argument("--source", help="Mail data folder (default: newest ~/Library/Mail/V*)")
    ap.add_argument("--attachments", action="store_true", help="also save attachments")
    ap.add_argument("--remote-images", action="store_true",
                    help="load remote images (off by default: blocks tracking pixels, may differ from Mail's look)")
    ap.add_argument("--overwrite", action="store_true")
    ap.add_argument("--chrome", help="path to a Chromium-based browser binary")
    ap.add_argument("-j", "--jobs", type=int, default=2)
    ap.add_argument("--list", action="store_true", help="list mailboxes and message counts, then exit")
    ap.add_argument("--limit", type=int, help="process at most N messages (for testing)")
    ap.add_argument("--list-json", action="store_true",
                    help="list accounts and mailboxes as JSON (used by the GUI), then exit")
    ap.add_argument("--progress-json", action="store_true",
                    help="print progress as one JSON object per line (used by the GUI)")
    args = ap.parse_args()

    root = find_mail_root(args.source)
    files = []
    counts = {}
    for p in iter_emlx(root):
        acct, box = mailbox_name(p, root)
        key = f"{acct}/{box}"
        counts[key] = counts.get(key, 0) + 1
        if not folder_matches(key, args):
            continue
        files.append(p)

    if args.list_json:
        names = account_names()
        boxes = []
        for k in sorted(counts):
            acct, _, path = k.partition("/")
            boxes.append({"key": k, "account": acct, "path": path, "count": counts[k]})
        print(json.dumps({"accounts": {b["account"]: names.get(b["account"].upper(), b["account"])
                                       for b in boxes}, "mailboxes": boxes}))
        return
    if args.list:
        for k in sorted(counts):
            print(f"{counts[k]:7d}  {k}")
        return
    if not args.output:
        ap.error("-o/--output is required")
    if args.limit:
        files = files[: args.limit]

    def emit(**ev):
        print(json.dumps(ev), flush=True)

    def fatal(message):
        if args.progress_json:
            emit(event="fatal", message=message)
            sys.exit(1)
        sys.exit(message)

    chrome = None
    if args.format == "pdf":
        chrome = find_chrome(args.chrome)
        if not chrome:
            fatal("PDF output needs Chrome, Chromium, Edge or Brave installed (or use --chrome PATH). "
                  "Alternatively use -f docx / -f rtf, which use macOS's built-in textutil.")
    elif args.format in ("docx", "rtf") and not shutil.which("textutil"):
        fatal("textutil not found (it ships with macOS).")

    total = len(files)
    if args.progress_json:
        emit(event="start", total=total, source=str(root))
    else:
        print(f"Source: {root}\nMessages to consider: {total}\n")
    stats = {"ok": 0, "skip": 0, "exists": 0, "error": 0}
    jobs = [(p, root, args, chrome) for p in files]
    with cf.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
        for i, (status, path) in enumerate(ex.map(process, jobs), 1):
            key = "error" if status.startswith("error") else status
            stats[key] += 1
            if key == "error":
                if args.progress_json:
                    emit(event="error", path=str(path), message=status)
                else:
                    print(f"  ! {path}: {status}", file=sys.stderr)
            if args.progress_json:
                if i % 5 == 0 or i == total:
                    emit(event="progress", done=i, total=total, **stats)
            elif i % 25 == 0 or i == total:
                print(f"  {i}/{total}  ok={stats['ok']} skipped={stats['skip']+stats['exists']} errors={stats['error']}")
    if args.progress_json:
        emit(event="done", total=total, **stats)
    else:
        print("\nDone.", stats)


if __name__ == "__main__":
    main()
