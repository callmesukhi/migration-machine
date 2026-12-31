"""Drive `migrate receive` and `migrate send` against each other, typing the codes.

Usage: pair.py CODES OUTDIR NEW_SCRIPT OLD_SCRIPT [OLD_ARGS...]

NEW_SCRIPT and OLD_SCRIPT run migrate as the new and the old Mac would (each in its
own throwaway home). The new Mac runs `receive --no-bonjour`; once it prints the
address, the old Mac runs OLD_ARGS plus `--to 127.0.0.1:PORT`. When both have shown
their code, CODES decides what the people type:

  right   each code is typed on the other Mac
  encrypted   like right, with a test passphrase for the old Mac's capture
  wrong   a wrong code is typed on the old Mac until it gives up

Writes OUTDIR/{new,old}.out and OUTDIR/{new,old}.rc ("none" if it never started).
Exits 99 if something hung.
"""
import os
import re
import select
import signal
import subprocess
import sys
import time

codes, outdir, new_sh, old_sh = sys.argv[1:5]
old_args = sys.argv[5:]

CODE = re.compile(rb"type this code:\s+(\d{3} \d{3})")
PORT = re.compile(rb"--to \S+:(\d+)")


def start(cmd):
    return subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, start_new_session=True)


def type_line(p, text):
    try:
        p.stdin.write(text.encode() + b"\n")
        p.stdin.flush()
    except (BrokenPipeError, OSError):
        pass


procs = {"new": start([new_sh, "receive", "--no-bonjour", "--wait", "2m"])}
out = {"new": b"", "old": b""}
closed = set()
shown = {}
typed = False
hung = False
deadline = time.time() + 240

while True:
    if time.time() > deadline:
        hung = True
        break
    if "old" not in procs:
        m = PORT.search(out["new"])
        if m:
            procs["old"] = start([old_sh] + old_args + ["--to", "127.0.0.1:" + m.group(1).decode()])
            if codes == "encrypted":
                for _ in range(2):
                    type_line(procs["old"], "Correct-Horse-Battery-9")
        elif "new" in closed:
            break
    for name in procs:
        if name not in shown:
            m = CODE.search(out[name])
            if m:
                shown[name] = m.group(1).decode()
    if not typed and len(shown) == 2:
        typed = True
        if codes in ("right", "encrypted"):
            type_line(procs["new"], shown["old"])
            type_line(procs["old"], shown["new"])
        elif codes == "wrong":
            n = shown["new"]
            wrong = "%03d %s" % ((int(n[:3]) + 1) % 1000, n[4:])
            for _ in range(3):
                type_line(procs["old"], wrong)
    pipes = {procs[n].stdout: n for n in procs if n not in closed}
    if not pipes:
        if "old" in procs:
            break
        time.sleep(0.05)
        continue
    ready, _, _ = select.select(list(pipes), [], [], 0.5)
    for f in ready:
        chunk = os.read(f.fileno(), 65536)
        if chunk:
            out[pipes[f]] += chunk
        else:
            closed.add(pipes[f])

for name in ("new", "old"):
    rc = "none"
    p = procs.get(name)
    if p is not None:
        try:
            p.stdin.close()
        except OSError:
            pass
        try:
            rc = str(p.wait(timeout=1 if hung else 30))
        except subprocess.TimeoutExpired:
            hung = True
            os.killpg(p.pid, signal.SIGKILL)
            rc = "hung"
    with open(os.path.join(outdir, name + ".out"), "wb") as f:
        f.write(out[name])
    with open(os.path.join(outdir, name + ".rc"), "w") as f:
        f.write(rc + "\n")

sys.exit(99 if hung else 0)
