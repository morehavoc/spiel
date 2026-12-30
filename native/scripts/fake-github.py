#!/usr/bin/env python3
"""A folder standing in for GitHub Releases, for scripts/test-bands.sh and for trying real
updates on one Mac. Nothing here talks to GitHub.

  FAKE_GITHUB=<dir> fake-github.py gh ...           the few gh calls bands.sh and release.sh make
  FAKE_GITHUB=<dir> fake-github.py serve <port>     /releases/latest/download/<file> and
                                                    /releases/download/<tag>/<file>

It keeps GitHub's rules: a full release becomes "latest" when published, a pre-release never is;
lists are newest first and stop at --limit (30) or at one page unless --paginate is given.
FAKE_GH_FAIL=<word> makes every gh call whose arguments contain that word fail;
FAKE_GH_FAIL_AFTER=<word> makes them fail once they have done their work.
"""
import fnmatch, hashlib, json, os, pathlib, shutil, subprocess, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOME = pathlib.Path(os.environ["FAKE_GITHUB"])
STATE = HOME / "state.json"


def load():
    return json.loads(STATE.read_text()) if STATE.exists() else {"latest": None, "releases": []}


def save(state):
    STATE.write_text(json.dumps(state, indent=1))


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def files(tag):
    d = HOME / "assets" / tag
    return sorted(d.iterdir()) if d.is_dir() else []


def upload(tag, paths, clobber):
    d = HOME / "assets" / tag
    d.mkdir(parents=True, exist_ok=True)
    for p in map(pathlib.Path, paths):
        if (d / p.name).exists() and not clobber:
            fail(f"asset under the same name already exists: [{p.name}]")
        shutil.copyfile(p, d / p.name)


def jq(value, query):
    return subprocess.run(["jq", "-r", query], input=json.dumps(value), capture_output=True, text=True, check=True).stdout


def rest(r):
    stamp = lambda f: "%020d" % f.stat().st_mtime_ns  # sorts like created_at
    return {"tag_name": r["tagName"], "draft": r["isDraft"], "prerelease": r["isPrerelease"],
            "assets": [{"name": f.name, "state": "uploaded", "created_at": stamp(f)} for f in files(r["tagName"])]}


def api(argv):
    path = next(a for a in argv if a.startswith("repos/"))
    query = argv[argv.index("--jq") + 1]
    releases = [rest(r) for r in reversed(load()["releases"])]
    if "/releases/tags/" in path:
        found = [r for r in releases if r["tag_name"] == path.rsplit("/", 1)[1]]
        if not found:
            fail("gh: Not Found (HTTP 404)")
        sys.stdout.write(jq(found[0], query))
    elif "/releases?per_page=" in path:
        size = int(path.rsplit("=", 1)[1])
        pages = [releases[i:i + size] for i in range(0, len(releases), size)] or [[]]
        for page in pages if "--paginate" in argv else pages[:1]:
            sys.stdout.write(jq(page, query))
    else:
        fail(f"fake gh: api {path}")


def gh(argv):
    with open(HOME / "calls.log", "a") as log:
        log.write(" ".join(argv) + "\n")
    if os.environ.get("FAKE_GH_FAIL") and os.environ["FAKE_GH_FAIL"] in argv:
        fail("HTTP 502 (fake)")
    if argv[0] == "api":
        api(argv[1:])
        return
    if argv[0] != "release":
        fail(f"fake gh: {argv}")
    command, opts, args = argv[1], {}, []
    flags = {"--clobber", "--exclude-drafts", "--verify-tag"}
    rest = iter(argv[2:])
    for a in rest:
        if a.startswith("--") and "=" in a:
            k, v = a.split("=", 1)
            opts[k] = v
        elif a in flags or a in ("--prerelease", "--latest"):
            opts[a] = "true"
        elif a.startswith("--"):
            opts[a] = next(rest)
        else:
            args.append(a)
    state = load()
    releases = {r["tagName"]: r for r in state["releases"]}

    def out(value):
        sys.stdout.write(jq(value, opts["--jq"]) if "--jq" in opts else json.dumps(value))

    if command == "list":
        out(list(reversed(state["releases"]))[:int(opts.get("--limit", 30))])
        return
    tag = args[0] if args else state["latest"]
    if command == "create":
        if tag in releases:
            fail("a release with the same tag name already exists")
        pre = opts.get("--prerelease") == "true"
        state["releases"].append({"tagName": tag, "isDraft": False, "isPrerelease": pre, "name": opts.get("--title", tag)})
        if not pre and opts.get("--latest", "true") == "true":
            state["latest"] = tag
        upload(tag, args[1:], False)
        save(state)
        return
    if tag not in releases:
        fail("release not found")
    r = releases[tag]
    if command == "view":
        out({**r, "assets": [{"name": f.name, "digest": "sha256:" + hashlib.sha256(f.read_bytes()).hexdigest()} for f in files(tag)]})
    elif command == "edit":
        if "--prerelease" in opts:
            r["isPrerelease"] = opts["--prerelease"] == "true"
        if opts.get("--latest") == "true":
            if r["isPrerelease"]:
                fail("HTTP 422: a pre-release cannot be latest")
            state["latest"] = tag
        if state["latest"] == tag and r["isPrerelease"]:
            state["latest"] = next((x["tagName"] for x in reversed(state["releases"]) if not x["isPrerelease"]), None)
        save(state)
    elif command == "upload":
        upload(tag, args[1:], "--clobber" in opts)
    elif command == "download":
        found = [f for f in files(tag) if fnmatch.fnmatch(f.name, opts["--pattern"])]
        if not found:
            fail("no assets match the file pattern")
        shutil.copyfile(found[0], opts["--output"])
    else:
        fail(f"fake gh: {argv}")


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        parts = self.path.split("?")[0].strip("/").split("/")
        tag = name = None
        if parts[:3] == ["releases", "latest", "download"]:
            tag, name = load()["latest"], parts[3]
        elif parts[:2] == ["releases", "download"]:
            tag, name = parts[2], parts[3]
        f = HOME / "assets" / str(tag) / str(name)
        ok = tag is not None and f.is_file() and not (HOME / "unserved").exists()
        slow = HOME / "slow"  # "<tag> <seconds>": answers for that tag wait
        if slow.exists() and slow.read_text().split()[0] == parts[2]:
            time.sleep(float(slow.read_text().split()[1]))
        body = f.read_bytes() if ok else b"Not Found"
        self.send_response(200 if ok else 404)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        with open(HOME / "requests.log", "a") as log:
            log.write(self.path + " " + str(args[1]) + "\n")


if sys.argv[1] == "gh":
    gh(sys.argv[2:])
    if os.environ.get("FAKE_GH_FAIL_AFTER") and os.environ["FAKE_GH_FAIL_AFTER"] in sys.argv:
        fail("HTTP 502 (fake), after the work was done")
else:
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), Handler).serve_forever()
