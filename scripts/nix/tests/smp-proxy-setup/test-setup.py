"""Test proxy setup, forwarding and retry locks from a patched SimpleXMQ checkout.

Run from the XauXat repository root:
    python3 scripts/nix/tests/smp-proxy-setup/test-setup.py /path/to/patched/simplexmq
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("checkout", type=Path, help="SimpleXMQ with the project patches applied")
args = parser.parse_args()
fixtures = Path(__file__).resolve().parent
agent = args.checkout / "src/Simplex/Messaging/Agent"
client = (agent / "Client.hs").read_text()
retry = (agent / "RetryInterval.hs").read_text()
selected = client.index("\n  selected@(ProtoServerWithAuth srv _)")
policy_start = client.index("\n", client.index("pure\n", selected))
policy_end = client.index("\n  where\n    connectProxy ", policy_start)
dispatch_start = client.index("  case sess_ of", client.index("\nwithProxySession c nm"))
dispatch_end = client.index("\n  where\n    proxySrv", dispatch_start)


def render(template, replacements):
    source = (fixtures / template).read_text()
    for marker, snippet in replacements.items():
        if source.count(marker) != 1:
            raise ValueError(f"Expected one {marker} in {template}")
        source = source.replace(marker, snippet)
    return source


with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    (work / "Main.hs").write_text(render("Harness.hs.in", {
        "-- ACTUAL_POLICY": client[policy_start:policy_end],
        "-- ACTUAL_DISPATCH": client[dispatch_start:dispatch_end],
    }))
    (work / "RetryLock.hs").write_text(render("RetryLock.hs.in", {
        "-- RETRY_TYPES": retry[retry.index("data RetryInterval ="):retry.index("withRetryInterval ::")],
        "-- RETRY_LOCK": retry[retry.index("withRetryLock2 ::"):],
    }))
    shutil.copyfile(fixtures / "TM.hs", work / "TM.hs")
    compiler = os.environ.get("GHC", "ghc")
    flags = ["-B" + os.environ["GHC_LIBDIR"]] if "GHC_LIBDIR" in os.environ else []
    subprocess.run([compiler, *flags, "-v0", "-threaded", "Main.hs", "-o", "test"], cwd=work, check=True)
    subprocess.run([str(work / "test")], cwd=work, check=True)
