"""Stop the dialer's daemon the way a console user does: Ctrl+Break.

Windows has no SIGTERM for native processes, so the graceful stop is a console
control event, and it only reaches a *process group*. Python can do both halves
- launch the daemon in its own group and send the event later - where
PowerShell can do neither.

    python daemon-stop.py <logfile> <seconds> <exe> [args...]

The daemon's stdout and stderr go to <logfile>. This script exits with the
daemon's own exit code, 2 if it did not stop in time, or 3 if the event could
not be sent.
"""

import ctypes
import signal
import subprocess
import sys
import time

# CTRL_BREAK rather than CTRL_C: a process created with CREATE_NEW_PROCESS_GROUP
# starts with Ctrl+C disabled, so a Ctrl+C event would be ignored by default.
CTRL_BREAK = signal.CTRL_BREAK_EVENT  # type: ignore[attr-defined]


def ensure_console() -> None:
    """Make sure this process has a console for the daemon to inherit.

    A parent without one (a service, some CI runners) leaves the child without
    one too, and GenerateConsoleCtrlEvent has nothing to deliver through.
    """
    kernel32 = ctypes.windll.kernel32
    if kernel32.GetConsoleWindow() == 0:
        kernel32.AllocConsole()


def main() -> int:
    if len(sys.argv) < 4:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 64

    log_path, seconds, *command = sys.argv[1:]
    ensure_console()

    with open(log_path, "wb") as log:
        daemon = subprocess.Popen(
            command,
            stdout=log,
            stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NEW_PROCESS_GROUP,
        )
        time.sleep(float(seconds))
        try:
            daemon.send_signal(CTRL_BREAK)
        except OSError as exc:
            print("cannot send CTRL_BREAK_EVENT: %s" % exc, file=sys.stderr)
            daemon.kill()
            daemon.wait()
            return 3
        try:
            return daemon.wait(timeout=15)
        except subprocess.TimeoutExpired:
            print("the daemon did not stop on CTRL_BREAK_EVENT", file=sys.stderr)
            daemon.kill()
            daemon.wait()
            return 2


if __name__ == "__main__":
    sys.exit(main())
