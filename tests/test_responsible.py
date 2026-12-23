"""Tests for sampler/responsible.py against the live process table. macOS only.

    /usr/bin/python3 -m unittest discover -s tests -v

No signal is sent unless REAPER_AF_LIVE_KILL=1, and then only to a child the test started.
The helper processes end by themselves when their stdin closes.
"""
import importlib.util
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SAMPLER = os.path.join(ROOT, "sampler", "responsible.py")
spec = importlib.util.spec_from_file_location("responsible", SAMPLER)
responsible = importlib.util.module_from_spec(spec)
spec.loader.exec_module(responsible)

HOLD = "import sys; f = open(sys.argv[1], 'w'); print('ready', flush=True); sys.stdin.read()"


def run(*args):
    return subprocess.run([sys.executable, SAMPLER, *args], capture_output=True, text=True, timeout=60)


class Holder:
    """A child that keeps one file open until its stdin is closed."""

    def __init__(self, path, extra_env=None):
        self.proc = subprocess.Popen([sys.executable, "-c", HOLD, path], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, text=True,
                                     env={**os.environ, **(extra_env or {})})
        self.proc.stdout.readline()
        self.pid = self.proc.pid

    def close(self):
        if not self.proc.stdin.closed:
            self.proc.stdin.close()
        self.proc.wait(timeout=10)
        self.proc.stdout.close()


class SamplerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = os.path.realpath(tmp.name)

    def holder(self, **env):
        h = Holder(os.path.join(self.dir, "held.txt"), env)
        self.addCleanup(h.close)
        return h

    def start_of(self, pid):
        return responsible.bsd_info(pid).start_tvsec

    def test_selftest_passes(self):
        r = run("selftest")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_sample_has_groups_and_consistent_memory(self):
        r = run("sample")
        self.assertEqual(r.returncode, 0, r.stderr)
        s = json.loads(r.stdout)
        self.assertTrue(s["groups"] and s["procs"])
        m = s["memory"]
        self.assertEqual(m["used"], m["app"] + m["wired"] + m["compressed"])
        self.assertTrue(all(p["mem"] is None or p["mem"] > 0 for p in s["procs"]))
        self.assertEqual(sum(g["count"] for g in s["groups"]), len(s["procs"]))
        self.assertFalse(any("env" in p or "argv" in p for p in s["procs"]))

    def test_who_pid_reports_owner_and_attribution(self):
        h = self.holder(REAPER_AF_OWNER="example-service")
        r = run("who", str(h.pid))
        self.assertEqual(r.returncode, 0, r.stderr)
        row = json.loads(r.stdout)[str(h.pid)]
        self.assertEqual(row["owner"], "example-service")
        self.assertTrue(row["group"] and row["via"] and row["responsible"]["pid"])

    def test_who_pid_not_running(self):
        self.assertEqual(run("who", "999999").returncode, 3)

    def test_who_rejects_what_is_not_a_pid(self):
        for arg in ("\u00b2", "99999999999999999999", "-1", "abc"):
            r = run("who", arg)
            self.assertEqual((r.returncode, r.stdout), (2, ""), f"{arg}: {r.stderr}")

    def test_who_path_finds_an_open_file(self):
        h = self.holder()
        r = run("who", "--path", self.dir)
        self.assertIn(r.returncode, (1, 3), r.stdout + r.stderr)  # 3: something else was unreadable
        self.assertIn(h.pid, [x["pid"] for x in json.loads(r.stdout)["holders"]])

    def test_who_path_on_an_unused_directory(self):
        r = run("who", "--path", self.dir)
        self.assertIn(r.returncode, (0, 3), r.stdout + r.stderr)
        self.assertEqual(json.loads(r.stdout)["holders"], [])

    def test_who_path_ignores_how_the_path_is_capitalised(self):
        nested = os.path.join(self.dir, "MixedCase")
        os.mkdir(nested)
        if not os.path.isdir(os.path.join(self.dir, "mixedcase")):
            self.skipTest("this filesystem is case-sensitive")
        h = Holder(os.path.join(nested, "held.txt"))
        self.addCleanup(h.close)
        r = run("who", "--path", os.path.join(self.dir, "mixedcase"))
        self.assertIn(h.pid, [x["pid"] for x in json.loads(r.stdout)["holders"]], r.stdout)

    def test_who_path_finds_a_working_directory(self):
        child = subprocess.Popen(["/bin/cat"], cwd=self.dir, stdin=subprocess.PIPE)
        self.addCleanup(child.wait)
        self.addCleanup(child.stdin.close)     # runs first: cleanups are last in, first out
        r = run("who", "--path", self.dir)
        held = {x["pid"]: x["because"] for x in json.loads(r.stdout)["holders"]}
        self.assertIn(f"cwd {self.dir}", held.get(child.pid, []), r.stdout)

    def test_an_empty_argument_does_not_pull_the_environment_into_argv(self):
        h = subprocess.Popen([sys.executable, "-c", "import sys; print(flush=True); sys.stdin.read()", "", "last"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, env={"PWD": self.dir, "X": "1"})
        self.addCleanup(h.wait)
        self.addCleanup(h.stdout.close)
        self.addCleanup(h.stdin.close)
        h.stdout.readline()
        argv, env = responsible.procargs(h.pid)
        self.assertEqual(argv[-2:], ["", "last"])
        self.assertEqual(env["PWD"], self.dir)

    def test_other_processes_survive_a_non_english_locale(self):
        with mock.patch.dict(os.environ, {"LC_ALL": "fr_FR.UTF-8", "LANG": "fr_FR.UTF-8"}):
            self.assertIn(1, responsible.ps_rows())

    def test_bad_arguments_are_refused_without_signalling(self):
        for args in (["kill", "999999:1", "999998"], ["kill", "999999:1", "--signal"],
                     ["sample", "--interval"], ["sample", "--interval", "soon"],
                     ["kill", "999999:1", "99999999999999999999:1"], ["kill", "\u0661:1"]):
            r = run(*args)
            self.assertEqual((r.returncode, r.stdout), (2, ""), f"{args}: {r.stderr}")

    def test_a_zombie_does_not_make_the_answer_unknown(self):
        child = subprocess.Popen([sys.executable, "-c", "pass"])
        self.addCleanup(child.wait)        # left unreaped until the test ends
        for _ in range(100):
            info = responsible.ps_rows().get(child.pid)
            if info and info["zombie"]:
                break
            time.sleep(0.1)
        self.assertTrue(responsible.ps_rows()[child.pid]["zombie"])
        out = json.loads(run("who", "--path", self.dir).stdout)
        self.assertNotIn(child.pid, out["unreadable_pids"])

    def test_shim_works_through_a_symlink(self):
        link = os.path.join(self.dir, "who-link")
        os.symlink(os.path.join(ROOT, "bin", "reaper-af-who"), link)
        r = subprocess.run([link, str(os.getpid())], capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(str(os.getpid()), json.loads(r.stdout))

    def test_kill_refuses_a_wrong_start_time(self):
        h = self.holder()
        with mock.patch.object(responsible.os, "kill") as sent:
            self.assertEqual(responsible.kill([f"{h.pid}:{self.start_of(h.pid) - 7}"], "TERM"), 1)
        sent.assert_not_called()

    def test_kill_signals_when_the_start_time_matches(self):
        h = self.holder()
        with mock.patch.object(responsible.os, "kill") as sent:
            self.assertEqual(responsible.kill([f"{h.pid}:{self.start_of(h.pid)}"], "TERM"), 0)
        sent.assert_called_once_with(h.pid, signal.SIGTERM)

    def test_kill_rejects_an_unknown_signal(self):
        self.assertEqual(run("kill", "999999:1", "--signal", "HUP").returncode, 2)

    @unittest.skipUnless(os.environ.get("REAPER_AF_LIVE_KILL") == "1", "set REAPER_AF_LIVE_KILL=1")
    def test_kill_really_ends_our_own_child(self):
        h = self.holder()
        r = run("kill", f"{h.pid}:{self.start_of(h.pid)}")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(h.proc.wait(timeout=10), -signal.SIGTERM)


if __name__ == "__main__":
    unittest.main()
