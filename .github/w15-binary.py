import fcntl, json, os, subprocess, sys, tempfile, threading, time, uuid
cli, side = sys.argv[1:3]
ok = True
def fixture():
    root = tempfile.mkdtemp(); c = os.path.join(root, "Agent/Commands"); os.makedirs(c)
    open(os.path.join(c, "active-scope"), "w").write("test")
    env = dict(os.environ, SNIP_SNAP_CLI_NO_LAUNCH="1", SNIP_SNAP_STORE_PATH=os.path.join(root, "items.json"))
    env.pop("SNIP_SNAP_APP_PATH", None)
    return c, env
def lock(c):
    f = open(os.path.join(c, "requests.lock"), "a+"); fcntl.flock(f, fcntl.LOCK_EX); return f
def run(name, args, env, during=lambda p: None):
    t = time.time(); p = subprocess.Popen([cli] + args, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    during(p)
    try: out, err = p.communicate(timeout=30); hung = False
    except subprocess.TimeoutExpired: p.kill(); out, err = p.communicate(); hung = True
    s = time.time() - t
    print(f"BINARY side={side} case={name} seconds={s:.1f} hung={hung} exit={p.returncode} stdout={out!r} stderr={err!r}", flush=True)
    return s, hung, p.returncode, err
def pending(c):
    d = os.path.join(c, "Pending"); return [f for f in os.listdir(d) if f.endswith(".json")] if os.path.isdir(d) else []
def check(what, value):
    global ok
    print(f"CHECK side={side} {what}: {'ok' if value else 'FAILED'}", flush=True); ok = ok and value
i = str(uuid.uuid4()).upper()
c, env = fixture(); h = lock(c)
s, hung, code, err = run("before-json", ["add", "--json", "--request-id", i, "x"], env)
if side == "before":
    check("old CLI hangs", hung); sys.exit(0 if ok else 1)
check("stops near 10 s", 9.5 < s < 15 and not hung and code == 1)
check("app_unavailable", json.loads(err)["code"] == "app_unavailable" and json.loads(err)["requestID"] == i)
check("nothing queued", not pending(c))
check("says only this attempt was not sent", "nothing was sent this time" in err and f"snipsnap status {i}" in err and "did not run" not in err)
s, hung, code, err = run("before-text-id", ["add", "--request-id", i, "x"], env)
check("plain output says the same", "nothing was sent this time" in err and f"snipsnap status {i}" in err and "did not run" not in err)
s, hung, code, err = run("before-text", ["add", "x"], env); h.close()
check("a new request did not run", "did not run" in err and "safe to run" in err)
for fmt in (["--json"], []):
    c, env = fixture(); i = str(uuid.uuid4()).upper(); held = []
    def hold(p):
        while not pending(c) and p.poll() is None: time.sleep(0.001)
        held.append(lock(c))
    s, hung, code, err = run("after" + "".join(fmt), ["add", *fmt, "--request-id", i, "x"], env, hold)
    check("stops near 10 s", 9.5 < s < 16 and not hung and code == 1 and "unknown" in err)
    if fmt: check("outcome_unknown", json.loads(err)["code"] == "outcome_unknown" and json.loads(err)["requestID"] == i)
c, env = fixture(); h = lock(c); threading.Timer(8, h.close).start()
s, hung, code, err = run("released-at-8s", ["add", "--json", "x"], env)
check("continues, then finds no app", 12 < s < 18 and "No command was queued" in err)
sys.exit(0 if ok else 1)
