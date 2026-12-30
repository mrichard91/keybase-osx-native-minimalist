import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class BackendEnvironmentTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("go"), "Go is needed to inspect effective build settings")
    def test_saved_and_inherited_settings_cannot_bypass_build_policy(self):
        script = Path(__file__).resolve().parents[1] / "backend-environment.sh"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".go-version").write_text("1.27.3\n")
            (root / ".macos-version").write_text("13.0\n")
            saved = root / "go.env"
            saved.write_text("GOPRIVATE=*\nGONOSUMDB=*\nGONOPROXY=*\nGOINSECURE=*\n"
                             "GOFLAGS=-trimpath\nGOSUMDB=off\nGOPROXY=http://example.invalid\n")
            environment = os.environ.copy()
            environment.update(PROJECT_ROOT=str(root), GOENV=str(saved), GOPRIVATE="*", GONOSUMDB="*",
                               GONOPROXY="*", GOINSECURE="*", GOSUMDB="off", GOFLAGS="-trimpath",
                               GOPROXY="http://example.invalid", KEYBASE_MINIMAL_RELEASE="0")
            # `go env` is read-only. The local toolchain override is applied only
            # after sourcing policy, so this fixture never downloads a toolchain.
            result = subprocess.check_output(["/bin/bash", "-c",
                'source "$1"; [ "$GOENV" = off ] || exit 1; export GOTOOLCHAIN=local; "$2" env -json GOENV GOPRIVATE GONOSUMDB '
                'GONOPROXY GOINSECURE GOFLAGS GOSUMDB GOPROXY', "fixture", str(script), shutil.which("go")],
                env=environment, text=True, timeout=15)
            actual = json.loads(result)
            # `go env GOENV` reports an empty filename when GOENV=off.
            self.assertEqual(actual, {"GOENV": "", "GOPRIVATE": "", "GONOSUMDB": "", "GONOPROXY": "",
                "GOINSECURE": "", "GOFLAGS": "", "GOSUMDB": "sum.golang.org", "GOPROXY": "https://proxy.golang.org,direct"})

    @unittest.skipUnless(shutil.which("go"), "Go is needed to inspect effective build settings")
    def test_inherited_target_and_compiler_cannot_change_the_helper(self):
        script = Path(__file__).resolve().parents[1] / "backend-environment.sh"
        go = shutil.which("go")
        host = json.loads(subprocess.check_output([go, "env", "-json", "GOHOSTOS", "GOHOSTARCH", "CC"],
            env={**{name: value for name, value in os.environ.items()
                    if name not in ("GOOS", "GOARCH", "GOEXPERIMENT", "CGO_ENABLED", "CC")},
                 "GOENV": "off", "GOTOOLCHAIN": "local"}, text=True, timeout=15))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".go-version").write_text("1.27.3\n")
            (root / ".macos-version").write_text("13.0\n")
            environment = os.environ.copy()
            environment.update(PROJECT_ROOT=str(root), KEYBASE_MINIMAL_RELEASE="0", GOOS="plan9",
                               GOARCH="amd64" if host["GOHOSTARCH"] != "amd64" else "arm64",
                               GOEXPERIMENT="noswissmap", CGO_ENABLED="0", CC="/usr/bin/false", CXX="/usr/bin/false",
                               AR="/usr/bin/false", GOARM64="v9.5", GOAMD64="v4")
            result = subprocess.check_output(["/bin/bash", "-c",
                'source "$1"; export GOTOOLCHAIN=local; "$2" env -json GOOS GOARCH GOEXPERIMENT CGO_ENABLED CC CXX AR',
                "fixture", str(script), go], env=environment, text=True, timeout=15)
            actual = json.loads(result)
            self.assertEqual((actual["GOOS"], actual["GOARCH"]), (host["GOHOSTOS"], host["GOHOSTARCH"]))
            self.assertEqual((actual["GOEXPERIMENT"], actual["CGO_ENABLED"], actual["CC"]), ("", "1", host["CC"]))
            self.assertNotIn("/usr/bin/false", (actual["CXX"], actual["AR"]))
