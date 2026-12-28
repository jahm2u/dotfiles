#!/usr/bin/env python3
"""tg_review.py -- send Jeff a UX review video on Telegram, then read his replies.

    tg_review.py send VIDEO.mp4 --caption "text" [--tag o6b]   prints: SENT <message_id> <utc-iso>
    tg_review.py text "message" [--tag o6b]                    prints: SENT <message_id> <utc-iso>
    tg_review.py replies --since <utc-iso> [--wait SECS]       prints Jeff's DMs after that time, one per line
    tg_review.py media <row id> [--out PATH]                   duda only: copies a reply's photo/video/file here
    tg_review.py api --via duda < call.json                    duda only: one Bot API call, prints Telegram's JSON

Sends through Baba's bot to Jeff's DM (the same line `seatctl tg` uses), with
sendVideo / sendMessage only, never getUpdates (that would steal the platform bot's
updates). Jeff's replies are read read-only from Baba's message_cache on CT 212, where
the platform stores every DM to the bot. Credentials come from BabaFlow/.env and are
never printed. Both directions are appended to the org seat's run/tg.log, so the seat
sees the thread too.
"""
import argparse, base64, json, os, re, subprocess, sys, tempfile, time, uuid, urllib.parse, urllib.request
from datetime import datetime, timezone

HOME = os.path.expanduser("~")
FLEET = os.environ.get("BABA_FLEET") or f"{HOME}/repos/01_business/tp/baba-brain/repos/fleet"
BABAFLOW = os.environ.get("BABAFLOW_REPO") or f"{HOME}/repos/01_business/tp/baba-brain/repos/BabaFlow"
SEAT_DIR = os.environ.get("ORG_SEAT_DIR") or f"{FLEET}/run"
MAX_BYTES = 49 * 1024 * 1024  # Bot API upload cap is 50 MB


def env():
    path = os.environ.get("BABAFLOW_ENV") or f"{BABAFLOW}/.env"
    out = {}
    for line in open(path):
        m = re.match(r"\s*([A-Z_]+)\s*=\s*(.*)", line)
        if m:
            out[m.group(1)] = m.group(2).strip().strip("'\"")
    tok, chat = out.get("BABA_TELEGRAM_BOT_TOKEN"), out.get("DEVBOT_OPERATOR_TELEGRAM_ID")
    if not tok or not chat:
        sys.exit("BABA_TELEGRAM_BOT_TOKEN / DEVBOT_OPERATOR_TELEGRAM_ID missing from BabaFlow/.env")
    return tok, chat


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def log(direction, text):
    try:
        os.makedirs(SEAT_DIR, exist_ok=True)
        with open(f"{SEAT_DIR}/tg.log", "a") as f:
            f.write(f"{now_iso()} {direction} {re.sub(r'\s+', ' ', text).strip()}\n")
    except OSError:
        pass


def call(method, fields, files=None):
    tok, _ = env()
    url = f"https://api.telegram.org/bot{tok}/{method}"
    if files:
        b = uuid.uuid4().hex
        parts = []
        for k, v in fields.items():
            parts.append(f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
        for k, (name, data, ctype) in files.items():
            parts.append(f'--{b}\r\nContent-Disposition: form-data; name="{k}"; filename="{name}"\r\n'
                         f'Content-Type: {ctype}\r\n\r\n'.encode() + data + b"\r\n")
        body = b"".join(parts) + f"--{b}--\r\n".encode()
        req = urllib.request.Request(url, body, {"Content-Type": f"multipart/form-data; boundary={b}"})
    else:
        req = urllib.request.Request(url, json.dumps(fields).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=300) as r:
        res = json.load(r)
    if not res.get("ok"):
        sys.exit(f"telegram {method}: {res.get('description')}")
    return res["result"]["message_id"]


def tagged(text, tag):
    return f"[{tag}] {text}" if tag else text


# Reads one key from /opt/duda/.env without sourcing it (sourcing executes unquoted values).
DUDA_VAL = r'''val() { sed -nE "s/^$1=['\"]?([^'\"]*)['\"]?\$/\1/p" /opt/duda/.env | tail -1; }'''

DUDA_SEND = "\nset -eu\n" + DUDA_VAL + r'''
TELEGRAM_BOT_TOKEN=$(val TELEGRAM_BOT_TOKEN)
# group = the ajudaduda dev Telegram group (Jeff 2026-10-18: his channel now); dm = his bot DM
if [ "${4:-group}" = dm ]; then CHAT=$(val TELEGRAM_ADMIN_ID); else CHAT=$(val OPS_ALERT_CHAT_ID); fi
F=$1; CAPF=$5; CAP=$(cat "$CAPF"); rm -f "$CAPF"
[ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${CHAT:-}" ] || { [ "$F" = "-" ] || rm -f "$F"; echo "NO-DUDA-CREDS"; exit 3; }
# --form-string: with -F, a caption starting with @ or < is read as a file name
if [ "$F" = "-" ]; then
  curl -sS --max-time 60 "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendMessage" \
    --data-urlencode "chat_id=$CHAT" --data-urlencode "text=$CAP" -d disable_web_page_preview=true
else
  trap 'rm -f "$F"' EXIT
  # --http1.1: on 2026-11-20 every upload over HTTP/2 from CT 205 ended in curl (92) PROTOCOL_ERROR
  curl -sS --http1.1 --max-time 300 "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendVideo" \
    --form-string "chat_id=$CHAT" --form-string "caption=$CAP" -F supports_streaming=true \
    -F "width=$2" -F "height=$3" -F "video=@$F"
fi
'''


def blank_lead(video):
    """Seconds of blank (all-white or all-black) frames at the start. Telegram uses the
    first frame as the preview, so a recording that opens on a loading page arrives as an
    empty thumbnail (Jeff, 2026-10-18, #503 v4: "the preview here is a bit broken")."""
    lead = 0.0
    for vf in ("negate,blackdetect=d=0:pic_th=0.98", "blackdetect=d=0:pic_th=0.98"):
        err = subprocess.run(["ffmpeg", "-hide_banner", "-i", video, "-vf", vf, "-an", "-f", "null", "-"],
                             capture_output=True, text=True, timeout=300).stderr
        m = re.search(r"black_start:0(?:\.0+)?\s+black_end:([\d.]+)", err)
        if m:
            lead = max(lead, float(m.group(1)))
    return lead


def normalize(video):
    """Re-encode to square pixels, even dimensions, yuv420p and faststart, and return
    (path, width, height). Telegram stretches a video sent without width/height or with a
    non-square sample aspect ratio (Jeff, 2026-10-17: the #437 video was "weirdly stretched";
    the O7 v6 file had SAR 42200:29523)."""
    out = os.path.join(tempfile.gettempdir(), f"tgnorm-{uuid.uuid4().hex[:8]}.mp4")
    # Screen recordings carry no sound, but voiceover previews do (2026-10-25: the
    # unconditional -an sent Thais's VO preview to the group silent). Keep audio when present.
    has_audio = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
                                "stream=index", "-of", "csv=p=0", video],
                               capture_output=True, text=True).stdout.strip() != ""
    audio = ["-c:a", "aac", "-b:a", "160k", "-ac", "2"] if has_audio else ["-an"]
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-ss", f"{blank_lead(video):.2f}", "-i", video,
                    "-vf", "scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1",
                    "-c:v", "libx264", "-crf", "26", "-pix_fmt", "yuv420p",
                    *audio, "-movflags", "+faststart", out], check=True, timeout=600)
    dims = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0",
                           "-show_entries", "stream=width,height", "-of", "csv=p=0", out],
                          capture_output=True, text=True, check=True).stdout.strip().split(",")
    return out, int(dims[0]), int(dims[1])


def normalized_bytes(video):
    """normalize() and read it back, refusing anything over the Bot API's 50 MB."""
    norm, w, h = normalize(video)
    data = open(norm, "rb").read()
    os.remove(norm)
    if len(data) > MAX_BYTES:
        sys.exit(f"{video} is {len(data)//1048576} MB; Telegram bots take 50 MB. Re-encode smaller "
                 "(ffmpeg -i in.mp4 -vf scale=390:-2 -crf 30 out.mp4).")
    return data, w, h


def duda(video, text, to="group"):
    """Send through the Duda production bot on CT 205: the token never leaves the box.
    Every temp file carries this send's id, so two builders sending at once don't collide."""
    def push(local_bytes, remote):
        subprocess.run(["ssh", "-o", "BatchMode=yes", "mox", f"pct exec 205 -- sh -c 'cat > {remote}'"],
                       input=local_bytes, check=True, timeout=600)
    base = f"/tmp/duda-review-{uuid.uuid4().hex[:8]}"
    target, w, h = "-", 0, 0
    if video:
        data, w, h = normalized_bytes(video)
        target = f"{base}.mp4"
        push(data, target)
    push(text.encode(), f"{base}.txt")
    push(DUDA_SEND.encode(), f"{base}.sh")
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", "mox",
                        f"pct exec 205 -- sh {base}.sh {target} {w} {h} {to} {base}.txt; pct exec 205 -- rm -f {base}.sh"],
                       capture_output=True, text=True, timeout=600)
    try:
        res = json.loads(p.stdout.strip().splitlines()[0])
    except Exception:
        sys.exit(f"duda send failed: {(p.stdout + p.stderr).strip()[:200]}")
    if not res.get("ok"):
        sys.exit(f"duda telegram: {res.get('description')}")
    return res["result"]["message_id"]


def cmd_send(a):
    if a.via == "duda":
        stamp = now_iso(); cap = tagged(a.caption, a.tag)[:1000]
        mid = duda(a.video, cap, a.to)
        log("->", f"#{mid} [duda {a.to}] [video {os.path.basename(a.video)}] {cap}")
        print(f"SENT {mid} {stamp} via duda to {a.to}"); return
    data, w, h = normalized_bytes(a.video)
    _, chat = env()
    cap = tagged(a.caption, a.tag)[:1000]
    stamp = now_iso()
    mid = call("sendVideo", {"chat_id": chat, "caption": cap, "supports_streaming": "true",
                             "width": str(w), "height": str(h)},
               {"video": (os.path.basename(a.video), data, "video/mp4")})
    log("->", f"#{mid} [video {os.path.basename(a.video)}] {cap}")
    print(f"SENT {mid} {stamp}")


def cmd_text(a):
    if a.via == "duda":
        stamp = now_iso(); text = tagged(a.message, a.tag)[:4000]
        mid = duda(None, text, a.to)
        log("->", f"#{mid} [duda {a.to}] {text}")
        print(f"SENT {mid} {stamp} via duda to {a.to}"); return
    _, chat = env()
    text = tagged(a.message, a.tag)[:4000]
    stamp = now_iso()
    mid = call("sendMessage", {"chat_id": chat, "text": text, "disable_web_page_preview": True})
    log("->", f"#{mid} {text}")
    print(f"SENT {mid} {stamp}")


def fetch_since(since):
    _, chat = env()
    prog = ("const db=require('better-sqlite3')('/opt/babaflow/data/message_cache.db',{readonly:true});"
            "const rt=db.pragma('table_info(message_cache)').some(c=>c.name==='reply_to_message_id')"
            "?',reply_to_message_id':'';"
            "const rows=db.prepare(\"SELECT id,created_at,message_text,screenshot_url\"+rt+\" FROM message_cache "
            "WHERE org_id = -1 AND CAST(telegram_chat_id AS TEXT) = ? AND created_at > ? ORDER BY id\")"
            f".all({json.dumps(str(chat))},{json.dumps(since)});"
            "process.stdout.write(JSON.stringify(rows));")
    b64 = base64.b64encode(prog.encode()).decode()
    remote = f"pct exec 212 -- bash -lc 'cd /opt/babaflow && echo {b64} | base64 -d | node'"
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "mox", remote],
                       capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        sys.exit(f"reply fetch failed: {(p.stderr or p.stdout).strip()[:200]}")
    return json.loads(p.stdout or "[]")


GROUP_MARK = "DUDA_GROUP_ID="
# Prints only the OPS_ALERT_CHAT_ID line's value, behind a marker; the rest of .env never leaves CT 205.
DUDA_GROUP_SH = DUDA_VAL + f'''
echo "{GROUP_MARK}$(val OPS_ALERT_CHAT_ID 2>/dev/null)"
'''


def chat_kind(chat_id, group_id):
    """review_replies.chat_id -> "group" | "dm" | "other", or None for a null chat_id.
    DM rows are stored as chat_id 0 (ajudaduda migration 0044), so 0 or positive is "dm".
    "group" only for the dev group itself: today that matches the bot, which stores a group row
    only when chat.id === OPS_ALERT_CHAT_ID (ajudaduda src/services/review-replies.ts:175-178).
    An unknown group id (None) never yields "group": fail closed."""
    if chat_id is None:
        return None
    chat_id = int(chat_id)
    if chat_id >= 0:
        return "dm"
    return "group" if group_id is not None and chat_id == group_id else "other"


def parse_duda_output(out):
    """Split the remote output into (dev group id or None, rows). The first line may be the
    GROUP_MARK line; the rest is psql -At's json_agg, which it splits over several lines."""
    group_id, body = None, (out or "").splitlines()
    if body and body[0].startswith(GROUP_MARK):
        v = body.pop(0)[len(GROUP_MARK):].strip().strip("'\"")
        group_id = int(v) if re.fullmatch(r"-?\d+", v) else None
    text = "\n".join(body).strip()
    return group_id, json.loads(text or "[]")


def annotate_chat(rows, group_id):
    """Add `chat` to each row with a non-null chat_id; every other key stays as it was."""
    for r in rows:
        kind = chat_kind(r.get("chat_id"), group_id)
        if kind is not None:
            r["chat"] = kind
    return rows


def fetch_since_duda(since):
    """Jeff's replies in the ajudaduda dev group (and his Duda DM). The Duda bot saves every one
    into prod Postgres `review_replies` (#414/#478); BabaFlow's message_cache never sees them.
    Read-only, over ssh to CT 206 (duda-pg). The SQL travels base64 so no quoting can break it.
    The same ssh call first reads the dev group's id from CT 205 (only that one .env line), so
    each row can say which chat it came from."""
    sql = ("SELECT coalesce(json_agg(r ORDER BY r.created_at), '[]') FROM ("
           "SELECT id, to_char(received_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"') AS created_at, "
           "text AS message_text, tag, replied_to_message_id, media_kind, sender_first_name, sender_telegram_id, chat_id "
           "FROM review_replies "
           f"WHERE received_at > {json.dumps(since).replace(chr(34), chr(39))}::timestamptz) r")
    b64 = base64.b64encode(sql.encode()).decode()
    gb64 = base64.b64encode(DUDA_GROUP_SH.encode()).decode()
    remote = (f"pct exec 205 -- sh -c \"$(echo {gb64} | base64 -d)\" 2>/dev/null; "
              f"pct exec 206 -- su postgres -s /bin/sh -c "
              f"'cd /tmp && echo {b64} | base64 -d | psql -v ON_ERROR_STOP=1 -d duda -At'")
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "mox", remote],
                       capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        out = re.sub(rf"^{GROUP_MARK}.*\n?", "", p.stdout or "", flags=re.M)  # never print the group id
        sys.exit(f"duda reply fetch failed: {(p.stderr or out).strip()[:200]}")
    group_id, rows = parse_duda_output(p.stdout)
    return annotate_chat(rows, group_id)


SENT_RE = re.compile(r"^\S+ -> #(\d+) (?:\[video [^\]]*\] )?(?:\[([^\]]+)\])?")


def sent_tags():
    """message_id -> tag for every message sent through Baba's bot, from tg.log. `[duda ...]`
    lines are the Duda bot's ids, another id space, so they are skipped."""
    tags = {}
    try:
        lines = open(f"{SEAT_DIR}/tg.log").read().splitlines()
    except OSError:
        return tags
    for line in lines:
        if " -> #" not in line or re.search(r" -> #\d+ \[duda ", line):
            continue
        m = SENT_RE.match(line)
        if m:
            tags[int(m.group(1))] = m.group(2)
    return tags


def reply_suffix(r, tags):
    rid = r.get("reply_to_message_id")
    if not rid:
        return ""
    return f" reply to #{rid} [{tags.get(int(rid)) or '-'}]"


def cmd_replies(a):
    since = a.since  # message_cache stores ISO 'YYYY-MM-DDTHH:MM:SS.mmmZ', so ISO compares in order
    deadline = time.time() + (a.wait or 0)
    while True:
        rows = fetch_since_duda(since) if a.via == "duda" else fetch_since(since)
        if rows or time.time() >= deadline:
            break
        time.sleep(30)
    if getattr(a, "json", False):
        print(json.dumps(rows, ensure_ascii=False))
        return
    tags = sent_tags() if a.via != "duda" and any(r.get("reply_to_message_id") for r in rows) else {}
    for r in rows:
        extra = f" (screenshot: {r['screenshot_url']})" if r.get("screenshot_url") else ""
        who = ""
        if a.via == "duda":
            who = f"{r.get('sender_first_name') or '?'}: "
            chat = f", chat {r['chat']}" if r.get("chat") else ""
            extra += f" [row {r['id']}, tag {r.get('tag') or '-'}, reply to #{r.get('replied_to_message_id') or '-'}{chat}]"
            if r.get("media_kind"): extra += f" ({r['media_kind']} attached: tg_review.py media {r['id']})"
        else:
            extra += reply_suffix(r, tags)
        print(f"{r['created_at']} #{r['id']} {who}{r['message_text']}{extra}")
    if not rows:
        print("NO-REPLY-YET")


def cmd_media(a):
    """A review reply's attachment, by `review_replies` row id. The Duda CLI on CT 205 downloads it
    with the bot token there (`cli review-replies media`); only the file's bytes leave the box."""
    rid = str(int(a.id))
    tmp = f"/tmp/duda-media-{uuid.uuid4().hex[:8]}"
    # Sourcing .env in sh executes unquoted values (and echoes them on failure); pct exec's PATH
    # also lacks /usr/local/bin, where node lives. node --env-file parses .env without a shell.
    run = (f"pct exec 205 -- sh -c 'cd /opt/duda && PATH=/usr/local/bin:$PATH "
           f"node --env-file=.env --import tsx src/cli.ts review-replies media {rid} --out {tmp}'")
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "mox", run],
                       capture_output=True, text=True, timeout=180)
    try:
        info = json.loads([l for l in p.stdout.splitlines() if l.startswith("{")][-1])
    except Exception:
        subprocess.run(["ssh", "-o", "BatchMode=yes", "mox", f"pct exec 205 -- rm -f {tmp}"], timeout=60)
        sys.exit(f"duda media failed: {(p.stdout + p.stderr).strip()[-300:]}")
    try:
        got = subprocess.run(["ssh", "-o", "BatchMode=yes", "mox", f"pct exec 205 -- cat {tmp}"],
                             capture_output=True, check=True, timeout=600).stdout
    finally:
        subprocess.run(["ssh", "-o", "BatchMode=yes", "mox", f"pct exec 205 -- rm -f {tmp}"], timeout=60)
    out = a.out or f"/tmp/duda-reply-{rid}.{info.get('ext') or 'bin'}"
    with open(out, "wb") as f:
        f.write(got)
    print(f"MEDIA {rid} {info.get('mediaKind') or '-'} {len(got)} bytes -> {out}")


# What the org seat's pinned messages need, and nothing else: no method that reads a chat, takes
# the bot's updates or deletes a message.
API_METHODS = ("sendMessage", "editMessageText", "pinChatMessage", "unpinChatMessage")

# $0 = method, $1 = group|dm, stdin = the form-encoded parameters. The chat id is added here, so
# neither it nor the token leaves CT 205. Nothing is written to disk.
DUDA_API = "set -eu\n" + DUDA_VAL + r'''
T=$(val TELEGRAM_BOT_TOKEN)
if [ "$1" = dm ]; then C=$(val TELEGRAM_ADMIN_ID); else C=$(val OPS_ALERT_CHAT_ID); fi
[ -n "$T" ] && [ -n "$C" ] || { echo NO-DUDA-CREDS; exit 3; }
exec curl -sS --connect-timeout 5 --max-time 9 "https://api.telegram.org/bot$T/$0" \
  --data-urlencode "chat_id=$C" --data-binary @-
'''


def api_form(raw):
    """stdin's JSON -> (method, chat, form body). Exits 2 on anything outside the contract, before
    any network call."""
    def bad(why):
        print(f"api: {why}", file=sys.stderr)
        sys.exit(2)
    try:
        req = json.loads(raw)
    except ValueError:
        bad("stdin is not JSON")
    if not isinstance(req, dict) or set(req) - {"method", "chat", "params"}:
        bad('stdin must be {"method", "chat", "params"}')
    method, chat, params = req.get("method"), req.get("chat"), req.get("params", {})
    if method not in API_METHODS:
        bad(f"method must be one of {', '.join(API_METHODS)}")
    if chat not in ("group", "dm"):
        bad("chat must be group or dm")
    if not isinstance(params, dict):
        bad("params must be an object")
    if "chat_id" in params:
        bad("chat_id is added on CT 205; name the chat with \"chat\"")
    form = {k: v if isinstance(v, str) else json.dumps(v, ensure_ascii=False) for k, v in params.items()}
    return method, chat, urllib.parse.urlencode(form)


def cmd_api(a):
    """One Bot API call with the Duda bot. Prints Telegram's answer unchanged and exits 0 whether it
    says ok true or false; exits 1 only when Telegram gave no answer (a send may still have arrived)."""
    method, chat, form = api_form(sys.stdin.read())
    b64 = base64.b64encode(DUDA_API.encode()).decode()
    remote = f"pct exec 205 -- sh -c \"$(echo {b64} | base64 -d)\" {method} {chat}"
    try:
        p = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=4", "mox", remote],
                           input=form, capture_output=True, text=True, timeout=14)
        out, why = p.stdout.strip(), f"exit {p.returncode}"
    except subprocess.TimeoutExpired:
        out, why = "", "no answer in 14 s"
    try:
        res = json.loads(out)
        if not isinstance(res, dict) or "ok" not in res:
            raise ValueError
    except ValueError:
        # The remote text is not repeated: it could carry the address with the token in it.
        print(f"api: Telegram was not reached ({why})", file=sys.stderr)
        sys.exit(1)
    if res["ok"] and method == "sendMessage":
        text = urllib.parse.parse_qs(form).get("text", [""])[0]
        log("->", f"#{res['result']['message_id']} [duda {chat}] {text}")
    print(out)


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("send"); s.add_argument("video"); s.add_argument("--caption", required=True); s.add_argument("--tag")
    t = sub.add_parser("text"); t.add_argument("message"); t.add_argument("--tag")
    for p in (s, t):
        p.add_argument("--via", choices=["duda", "baba"], default=None,
                       help="duda = the Duda production bot on CT 205 (AjudaDuda work); baba = Baba's bot, Jeff's "
                            "technical DM (BabaFlow and everything else). Default: picked from the current repo.")
        p.add_argument("--to", choices=["group", "dm"], default="group",
                       help="duda only: group = the ajudaduda dev Telegram group (default, Jeff 2026-10-18); dm = Jeff's bot DM")
    r = sub.add_parser("replies"); r.add_argument("--since", required=True); r.add_argument("--wait", type=int, default=0)
    r.add_argument("--json", action="store_true", help="print the rows as one JSON array (duda rows carry sender_telegram_id)")
    r.add_argument("--via", choices=["duda", "baba"], default=None,
                   help="duda = Jeff's replies in the ajudaduda dev group (prod PG review_replies); baba = BabaFlow's "
                        "message_cache. Default: picked from the current repo, like send.")
    m = sub.add_parser("media", help="duda only: copy a reply's attachment (row id from `replies`) to a local file")
    m.add_argument("id", type=int); m.add_argument("--out", help="local path (default /tmp/duda-reply-<id>.<ext>)")
    i = sub.add_parser("api", help="duda only: one Bot API call; stdin is {\"method\", \"chat\": \"group\"|\"dm\", "
                                   "\"params\"}, stdout is Telegram's JSON answer")
    i.add_argument("--via", choices=["duda"], required=True)
    a = ap.parse_args()
    if getattr(a, "via", "") is None:
        top = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True).stdout.strip()
        # The whole path and the origin URL, not the basename: a worktree is named after its task
        # (Golgi's task-92e3-..., 16 Dec), and a send from one went to Baba's DM instead of the group.
        origin = subprocess.run(["git", "config", "--get", "remote.origin.url"], capture_output=True, text=True).stdout.strip()
        a.via = "duda" if re.search(r"ajuda|duda", f"{top} {origin}", re.I) else "baba"
        print(f"via {a.via} (repo {top or '?'}, origin {origin or '?'})", file=sys.stderr)
    {"send": cmd_send, "text": cmd_text, "replies": cmd_replies, "media": cmd_media, "api": cmd_api}[a.cmd](a)


if __name__ == "__main__":
    main()
