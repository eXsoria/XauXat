"""Real Tor control/listener contract; CI runs this with Docker --network none."""
from pathlib import Path
import re
import signal
import socket
import subprocess
import tempfile
import time

with tempfile.TemporaryDirectory(prefix="xauxat-tor-contract-") as directory:
    state = Path(directory)
    control_file = state / "control"
    process = subprocess.Popen([
        "tor", "--ClientOnly", "1", "--DataDirectory", str(state),
        "--SocksPort", "127.0.0.1:auto", "--ControlPort", "127.0.0.1:auto",
        "--ControlPortWriteToFile", str(control_file), "--CookieAuthentication", "1",
        "--DisableNetwork", "1", "--Log", "err stderr",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(200):
            if process.poll() is not None:
                raise RuntimeError("Tor exited before opening its control socket")
            if control_file.exists() and (state / "control_auth_cookie").exists():
                match = re.fullmatch(r"PORT=127\.0\.0\.1:(\d+)\s*", control_file.read_text())
                cookie = (state / "control_auth_cookie").read_bytes()
                if match and len(cookie) == 32:
                    break
            time.sleep(0.05)
        else:
            raise RuntimeError("Tor did not open its control socket")
        with socket.create_connection(("127.0.0.1", int(match[1])), timeout=5) as control:
            with control.makefile("rb") as replies:
                def command(text):
                    control.sendall((text + "\r\n").encode("ascii"))
                    lines = []
                    while True:
                        line = replies.readline(8192).decode("ascii").rstrip("\r\n")
                        if not line.startswith("250"):
                            raise RuntimeError("Tor rejected a control command")
                        lines.append(line)
                        if line[3] == " ":
                            return lines

                def listener():
                    lines = command("GETINFO net/listeners/socks")
                    values = [line.split("=", 1)[1] for line in lines if "net/listeners/socks=" in line]
                    assert len(values) == 1
                    match = re.fullmatch(r'"127\.0\.0\.1:(\d+)"', values[0])
                    assert match, "SOCKS must bind only one loopback address"
                    return int(match[1])

                def handshake(port):
                    with socket.create_connection(("127.0.0.1", port), timeout=5) as connection:
                        connection.sendall(bytes([5, 1, 0]))
                        data = b""
                        while len(data) < 2:
                            part = connection.recv(2 - len(data))
                            assert part, "SOCKS closed during handshake"
                            data += part
                        assert data == bytes([5, 0])

                command("AUTHENTICATE " + cookie.hex())
                command("SETCONF DisableNetwork=0")
                handshake(listener())
                # Exact repair commands used by EmbeddedTorManager. Tor has no
                # external network interface in this container and no chat data.
                command("SETCONF DisableNetwork=1")
                command("SETCONF SocksPort=0")
                command('SETCONF SocksPort="127.0.0.1:auto" DisableNetwork=0')
                handshake(listener())
                configuration = command("GETCONF SocksPort DisableNetwork")
                assert "250-SocksPort=127.0.0.1:auto" in configuration or "250 SocksPort=127.0.0.1:auto" in configuration
                assert "250-DisableNetwork=0" in configuration or "250 DisableNetwork=0" in configuration
                print("Real Tor accepted bounded repair commands and reopened a loopback SOCKS listener; no Internet access.")
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


# iOS reclaims the loopback listeners of a suspended app and Tor keeps
# tracking the dead sockets. EmbeddedTorManager then replaces the control
# listener with a reload that names another port. This is the reload contract
# it relies on; the reclaim itself needs iOS and is covered on a device.
def wait_for(condition, message):
    for _ in range(200):
        if condition():
            return
        time.sleep(0.05)
    raise RuntimeError(message)


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class Control:
    def __init__(self, port, cookie):
        self.connection = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.replies = self.connection.makefile("rb")
        self.command("AUTHENTICATE " + cookie.hex())

    def command(self, text):
        self.connection.sendall((text + "\r\n").encode("ascii"))
        lines = []
        while True:
            line = self.replies.readline(8192).decode("ascii").rstrip("\r\n")
            if not line.startswith("250"):
                raise RuntimeError("Tor rejected a control command")
            lines.append(line)
            if line[3] == " ":
                return lines

    def value(self, key):
        return [line[4:] for line in self.command("GETCONF " + key)]

    def close(self):
        self.replies.close()
        self.connection.close()


with tempfile.TemporaryDirectory(prefix="xauxat-tor-reload-") as directory:
    state = Path(directory)
    control_file = state / "controlport"
    torrc = state / "xauxat-torrc"
    torrc.write_text("ControlPort auto\n")

    def control_port():
        match = re.fullmatch(r"PORT=127\.0\.0\.1:(\d+)\s*", control_file.read_text()) if control_file.exists() else None
        return int(match[1]) if match else None

    # The argument layout of the pinned wrapper plus EmbeddedTorManager.
    process = subprocess.Popen([
        "tor", "--allow-missing-torrc", "--ignore-missing-torrc", "--ClientOnly", "1",
        "--DataDirectory", str(state), "--CookieAuthentication", "1",
        "-f", str(torrc), "--ControlPortWriteToFile", str(control_file),
        "--SocksPort", "127.0.0.1:auto", "--DisableNetwork", "1", "--Log", "err stderr",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        cookie_file = state / "control_auth_cookie"
        wait_for(lambda: process.poll() is None and control_port() and cookie_file.exists()
                 and len(cookie_file.read_bytes()) == 32, "Tor did not open the control port from its torrc")
        cookie = cookie_file.read_bytes()
        first = control_port()
        control = Control(first, cookie)
        control.command("SETCONF DisableNetwork=0")

        # A reload of an unchanged file keeps the listener Tor already tracks,
        # which is why a reclaimed one never comes back by itself. The reload
        # has happened once the SETCONF above is back to its startup value.
        process.send_signal(signal.SIGHUP)
        wait_for(lambda: control.value("DisableNetwork") == ["DisableNetwork=1"], "Tor did not reload on SIGHUP")
        assert process.poll() is None and control_port() == first, "An unchanged reload must keep the listener"
        Control(first, cookie).close()

        # Naming another loopback port makes the same runtime open it, close
        # the old listener and rewrite the port file.
        second = free_port()
        assert second != first
        torrc.write_text("ControlPort 127.0.0.1:%d\n" % second)
        process.send_signal(signal.SIGHUP)
        wait_for(lambda: control_port() == second, "Tor did not move its control listener")
        assert process.poll() is None, "The reload must keep the runtime"
        try:
            socket.create_connection(("127.0.0.1", first), timeout=5).close()
            raise AssertionError("The replaced control listener must be closed")
        except ConnectionRefusedError:
            pass
        control.close()

        # The same cookie authenticates on the new listener, the options from
        # the command line survive and the repair reopens a loopback SOCKS port.
        control = Control(second, cookie)
        assert control.value("CookieAuthentication") == ["CookieAuthentication=1"]
        assert control.value("SocksPort") == ["SocksPort=127.0.0.1:auto"]
        assert control.value("ControlPort") == ["ControlPort=127.0.0.1:%d" % second]
        for arguments in ("DisableNetwork=1", "SocksPort=0", 'SocksPort="127.0.0.1:auto" DisableNetwork=0'):
            control.command("SETCONF " + arguments)
        listeners = [line.split("=", 1)[1] for line in control.command("GETINFO net/listeners/socks")
                     if "net/listeners/socks=" in line]
        assert len(listeners) == 1 and re.fullmatch(r'"127\.0\.0\.1:(\d+)"', listeners[0]), "SOCKS must stay on loopback"
        assert [line.split("=", 1)[1] for line in control.command("GETINFO net/listeners/control")
                if "net/listeners/control=" in line] == ['"127.0.0.1:%d"' % second], "One loopback control listener"
        control.close()
        print("Real Tor replaced its control listener on reload, kept cookie authentication and stayed on loopback.")
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
