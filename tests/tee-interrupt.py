"""Check tee -i against a plain tee in a private Windows console."""
import ctypes
from ctypes import wintypes
import os
import signal
import subprocess
import sys


def exercise(executable):
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    # Do not inherit an ignore flag from a job runner's process group.
    if not kernel.SetConsoleCtrlHandler(None, False):
        raise ctypes.WinError(ctypes.get_last_error())
    children = []
    try:
        # A separate reader for each pipe lets us wait until both tee
        # processes have configured their handlers and copied a byte.
        for args in ([executable], [executable, "-i"]):
            child = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            children.append(child)
            child.stdin.write(b"x")
            child.stdin.flush()
            if child.stdout.read(1) != b"x":
                raise RuntimeError("tee exited before the interrupt")
        regular, ignoring = children
        members = (wintypes.DWORD * 4)()
        count = kernel.GetConsoleProcessList(members, len(members))
        if count != 3 or set(members[:count]) != {os.getpid(), regular.pid, ignoring.pid}:
            raise RuntimeError("tee test requires its own console")
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        if not kernel.GenerateConsoleCtrlEvent(signal.CTRL_C_EVENT, 0):
            raise ctypes.WinError(ctypes.get_last_error())
        if regular.wait(timeout=10) == 0:
            raise RuntimeError("plain tee ignored Ctrl+C")
        output, _ = ignoring.communicate(b"after", timeout=10)
        if ignoring.returncode != 0 or output != b"after":
            raise RuntimeError("tee -i stopped copying after Ctrl+C")
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
            child.wait()


if __name__ == "__main__":
    exercise(sys.argv[1])
