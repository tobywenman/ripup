#!/usr/bin/env python3
"""Route the same stripped board with this router and with Freerouting, and compare.

usage: bench.py board.kicad_pcb [settings.zon]

Freerouting's result is kept and reused while the stripped board stays the same.
Set FRESH=1 to run it again, or SKIP_FREEROUTING=1 to leave it out.
FREEROUTING_PASSES limits its routing passes (default 100).

Both results get the same treatment: zones refilled, then KiCad's own design rule check.
Needs KiCad 10 with its Python module, Java, and the Freerouting jar (FREEROUTING_JAR).
Results are left in bench/work/<board>/.
"""
import collections, hashlib, json, os, shutil, subprocess, sys, time
import pcbnew

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JAR = os.environ.get("FREEROUTING_JAR", os.path.expanduser("~/.local/share/freerouting/freerouting-2.6.0.jar"))
PASSES = os.environ.get("FREEROUTING_PASSES", "100")
EXE = os.path.join(ROOT, "zig-out/bin/ripup")

if len(sys.argv) < 2:
    sys.exit(__doc__)
src = os.path.abspath(sys.argv[1])
settings = [os.path.abspath(p) for p in sys.argv[2:3]]
name = os.path.splitext(os.path.basename(src))[0]
work = os.path.join(ROOT, "bench/work", name)
os.makedirs(work, exist_ok=True)


def path(tag, ext="kicad_pcb"):
    return os.path.join(work, f"{tag}.{ext}")


def project(tag):
    shutil.copy(src[:-len("pcb")] + "pro", path(tag, "kicad_pro"))


def timed(cmd, **kw):
    """Runs a program: exit code, seconds, CPU seconds, peak memory in MB."""
    t = time.time()
    p = subprocess.Popen(cmd, **kw)
    _, status, use = os.wait4(p.pid, 0)
    p.returncode = os.waitstatus_to_exitcode(status)
    return p.returncode, time.time() - t, use.ru_utime + use.ru_stime, use.ru_maxrss / 1024


def freerouting(inp, out):
    dsn, ses = path("freerouting", "dsn"), path("freerouting", "ses")
    if os.path.exists(ses):
        os.remove(ses)
    board = pcbnew.LoadBoard(inp)
    assert pcbnew.ExportSpecctraDSN(board, dsn)
    with open(path("freerouting", "log"), "w") as log:
        code, *cost = timed(["java", "-jar", JAR, "--gui.enabled=false", "-de", dsn, "-do", ses, "-mp", PASSES],
                            cwd=work, stdout=log, stderr=log)
    assert code == 0
    assert pcbnew.ImportSpecctraSES(board, ses)
    board.Save(out)
    return cost


def ours(inp, out):
    code, *cost = timed([EXE, "route", inp, out, *settings])
    if code not in (0, 2):  # 2: some connections are missing
        sys.exit("router failed")
    return cost


def measure(tag, cost):
    pcb, report = path(tag), path(tag, "json")
    subprocess.run(["kicad-cli", "pcb", "drc", "--refill-zones", "--save-board", "--severity-all", "--format", "json",
                    "-o", report, pcb], check=True, stdout=subprocess.DEVNULL)
    d = json.load(open(report))
    count = collections.Counter(v["type"] for v in d["violations"] if v["severity"] == "error")
    segs, vias, back = 0, 0, 0.0
    length = 0.0
    for t in pcbnew.LoadBoard(pcb).GetTracks():
        if t.GetClass() == "PCB_VIA":
            vias += 1
        else:
            segs += 1
            mm = pcbnew.ToMM(t.GetLength())
            length += mm
            back += mm if t.GetLayer() == pcbnew.B_Cu else 0
    seconds, cpu, peak = cost
    return {"seconds": f"{seconds:.1f}", "CPU s": f"{cpu:.1f}", "peak MB": f"{peak:.0f}", "unconnected": len(d["unconnected_items"]),
            "DRC errors": sum(count.values()), "vias": vias, "track mm": f"{length:.0f}", "on back mm": f"{back:.0f}",
            "segments": segs}, dict(count)


for tag in ("stripped", "ours", "freerouting"):
    project(tag)
subprocess.run([EXE, "strip", src, path("stripped")], check=True)
rows = {}
rows["ripup"] = measure("ours", ours(path("stripped"), path("ours")))
if not os.environ.get("SKIP_FREEROUTING"):
    key = hashlib.sha256(b"".join(open(path("stripped", e), "rb").read() for e in ("kicad_pcb", "kicad_pro"))).hexdigest()
    saved = path("freerouting", "saved.json")
    old = json.load(open(saved)) if os.path.exists(saved) and not os.environ.get("FRESH") else {}
    if old.get("key") != key:
        old = {"key": key, "row": measure("freerouting", freerouting(path("stripped"), path("freerouting")))}
        json.dump(old, open(saved, "w"))
    rows["freerouting"] = old["row"]

keys = list(rows["ripup"][0])
print("\n| | " + " | ".join(keys) + " |\n|" + "---|" * (len(keys) + 1))
for who, (r, errors) in rows.items():
    print(f"| {who} | " + " | ".join(str(r[k]) for k in keys) + " |")
for who, (_, errors) in rows.items():
    if errors:
        print(who, "errors:", errors)
