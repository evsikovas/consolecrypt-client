"""Compare both protocol revisions in an isolated build, outside the shipped graph.

Run from a client checkout with Python 3.11+ and Cargo. The first run needs
the two pinned Git revisions and their public dependencies in the Cargo cache
or network access to fetch them. No user profile or server is involved.
"""
from pathlib import Path
import subprocess
import tempfile
import tomllib

BASELINE = "b13f632bf04d92753de8971c5ec0343ec68f3afe"
ROOT = Path(__file__).resolve().parents[2]


def main():
    rust = tomllib.loads((ROOT / "client/rust/Cargo.toml").read_text(encoding="utf-8"))
    models = tomllib.loads((ROOT / "crates/models/Cargo.toml").read_text(encoding="utf-8"))
    protocol = rust["workspace"]["dependencies"]["cc-protocol"]
    if models["dependencies"]["cc-protocol"] != protocol:
        raise ValueError("The client and model library must pin the same protocol")
    with tempfile.TemporaryDirectory(prefix="cc-time-") as path:
        project = Path(path)
        deps = []
        for name, rev in (("old", BASELINE), ("new", protocol["rev"])):
            deps.append(
                f'{name} = {{ package = "cc-protocol", git = "{protocol["git"]}", rev = "{rev}" }}'
            )
        (project / "Cargo.toml").write_text(
            '[package]\nname = "time-compat"\nversion = "0.0.0"\nedition = "2021"\npublish = false\n'
            '[dependencies]\nserde = "1"\nserde_json = "1"\n' + "\n".join(deps) + "\n",
            encoding="utf-8",
        )
        (project / "src").mkdir()
        (project / "src/main.rs").write_bytes(Path(__file__).with_suffix(".rs").read_bytes())
        subprocess.run(["cargo", "run", "--manifest-path", str(project / "Cargo.toml")],
                       cwd=ROOT, check=True)


if __name__ == "__main__":
    main()
