#!/usr/bin/env python3
"""Prepare committed public client/shared sources for an isolated builder."""
import argparse
import importlib.util
from pathlib import Path


def stage(root: Path, output: Path) -> int:
    spec = importlib.util.spec_from_file_location('public_export', Path(__file__).with_name('export-source.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    def build_input(name: str) -> bool:
        return module.publishable(name) and (
            name.startswith(('client/', 'crates/', 'runner/'))
            or name in {'LICENSE', 'rust-toolchain.toml', module.CLI_SKILL}
        )
    return len(module.copy_committed_sources(root, output, build_input))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument('--output', type=Path, required=True)
    arguments = parser.parse_args()
    count = stage(arguments.root.resolve(), arguments.output.resolve())
    print(f'Staged {count} public build source files; no private history or login files')
