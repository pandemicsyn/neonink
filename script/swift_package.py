"""Read-only SwiftPM queries shared by the Python checks."""

import functools
import json
import subprocess
import tempfile


@functools.cache
def package_manifest(directory):
    # dump-package otherwise queues behind the app's .build lock. Both checks
    # read the same manifest in one unittest process, even on an unbuilt tree.
    with tempfile.TemporaryDirectory() as scratch:
        return json.loads(subprocess.check_output(
            ["swift", "package", "--scratch-path", scratch, "dump-package"], cwd=directory,
        ))
